import Clutter from 'gi://Clutter';
import GObject from 'gi://GObject';
import St from 'gi://St';
import GLib from 'gi://GLib';
import Gio from 'gi://Gio';
import NM from 'gi://NM';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import * as ModalDialog from 'resource:///org/gnome/shell/ui/modalDialog.js';
import * as Dialog from 'resource:///org/gnome/shell/ui/dialog.js';

const COLOR_ACTIVE = '#2ecc71';
const COLOR_INACTIVE = '#e74c3c';
const UNIT_NAME = 'tor@default.service';
const STATE_FILE = '/var/lib/peel/state.json';
const TORCTL = '/usr/local/sbin/peel-ctl';
const MODE_FILE = '/run/peel/mode';   // contains 'direct' while Tor routing is OFF; absent = ON
const EXITS_MAX_AGE = 1800;  // seconds before the live exit list is refreshed

const TorButton = GObject.registerClass(
class TorButton extends PanelMenu.Button {
    _init(iconPath) {
        super._init(0.0, 'Peel', false);

        this._state = null;
        this._busy = false;
        this._refreshing = false;
        this._errorFrom = null;
        this._torActive = false;
        this._direct = this._readMode();   // true = Tor routing turned off by the user
        this._setShown(false);   // hidden until NetworkManager says we are online

        this._icon = new St.Icon({
            gicon: Gio.icon_new_for_string(iconPath),
            icon_size: 18,
            style_class: 'system-status-icon',
        });
        this.add_child(this._icon);
        this._setColor(false);

        this._buildMenu();
        this.menu.connect('open-state-changed', (_menu, open) => {
            if (open)
                this._onOpen();
        });

        this.connect('destroy', () => {
            this._destroyed = true;
            this._cancelIpCheck();
            this._dialog?.close();
            this._unwatch();
            this._unwatchNetwork();
        });

        this._watchTorUnit();
        this._watchNetwork();
    }

    // ------------------------------------------------------------ menu
    _buildMenu() {
        this._statusItem = new PopupMenu.PopupMenuItem('Tor: checking...', {reactive: false});
        this.menu.addMenuItem(this._statusItem);

        // exit IP as seen by check.torproject.org (only shown while Tor is connected)
        this._ipItem = new PopupMenu.PopupMenuItem('', {reactive: false});
        this._ipItem.visible = false;
        this.menu.addMenuItem(this._ipItem);

        // why the last action failed (hidden while there is nothing to report)
        this._errorItem = new PopupMenu.PopupMenuItem('', {reactive: false});
        this._errorItem.label.clutter_text.line_wrap = true;
        this._errorItem.label.set_style('max-width: 22em;');
        this._errorItem.visible = false;
        this.menu.addMenuItem(this._errorItem);

        this._routeItem = new PopupMenu.PopupMenuItem('New Tor route');
        this._routeItem.connect('activate', () => {
            this._run(['new-route']);
        });
        this.menu.addMenuItem(this._routeItem);

        this._sep1 = new PopupMenu.PopupSeparatorMenuItem();
        this.menu.addMenuItem(this._sep1);

        this._bridgeSub = new PopupMenu.PopupSubMenuMenuItem('Bridge');
        this.menu.addMenuItem(this._bridgeSub);

        this._exitSub = new PopupMenu.PopupSubMenuMenuItem('Exit country');
        this.menu.addMenuItem(this._exitSub);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        // Tor routing switch: ON by default; turning it OFF needs a confirmation
        this._modeItem = new PopupMenu.PopupMenuItem('');
        this._modeItem.connect('activate', () => {
            if (this._direct || !this._torActive)
                this._run(['set-mode', 'tor']);
            else
                this._confirmDisable();
        });
        this.menu.addMenuItem(this._modeItem);

        this._applyMode();
    }

    // ------------------------------------------------ Tor routing on/off
    _readMode() {
        try {
            const [, bytes] = GLib.file_get_contents(MODE_FILE);
            return new TextDecoder().decode(bytes).trim() === 'direct';
        } catch (e) {
            return false;   // no file = Tor routing ON (the default)
        }
    }

    // re-read the mode; update the menu and icon only if it changed
    _syncMode() {
        const direct = this._readMode();
        if (direct === this._direct)
            return;
        this._direct = direct;
        if (this._modeItem)
            this._applyMode();
    }

    _applyMode() {
        // Tor routing OFF: hide new-route, bridge and exit-country controls
        for (const item of [this._routeItem, this._sep1, this._bridgeSub, this._exitSub])
            item.visible = !this._direct;
        this._refreshStatus();
    }

    _confirmDisable() {
        this.menu.close();
        const dialog = new ModalDialog.ModalDialog({destroyOnClose: true});
        this._dialog = dialog;
        dialog.contentLayout.add_child(new Dialog.MessageDialogContent({
            title: 'Turn off Tor routing?',
            description:
                'This stops the local Tor service. Apps using its proxy will lose their Tor connection.',
        }));
        dialog.addButton({
            label: 'Cancel',
            action: () => dialog.close(),
            key: Clutter.KEY_Escape,
            default: true,
        });
        const off = dialog.addButton({
            label: 'Turn off Tor routing',
            action: () => {
                dialog.close();
                this._run(['set-mode', 'direct']);
            },
        });
        off.add_style_class_name('destructive-action');
        dialog.connect('closed', () => {
            if (this._dialog === dialog)
                this._dialog = null;
        });
        dialog.open();
    }

    _onOpen() {
        this._syncMode();
        this._loadState();
        this._rebuildMenus();
        const age = this._state?.exits_updated
            ? Math.floor(Date.now() / 1000) - this._state.exits_updated
            : Infinity;
        if (this._torActive && !this._direct && age > EXITS_MAX_AGE)
            this._run(['refresh-exits']);
        if (this._torActive && !this._direct) {
            if (this._ipState === 'failed')
                this._startIpCheck(false, 0);          // try again, shown as connecting
            else if (this._ipState !== 'checking' &&
                     (!this._ipAt || GLib.get_monotonic_time() - this._ipAt > 30 * 1000000))
                this._startIpCheck(true, 0);           // quiet refresh, nothing changes on screen
        }
    }

    _loadState() {
        try {
            const [, bytes] = GLib.file_get_contents(STATE_FILE);
            this._state = JSON.parse(new TextDecoder().decode(bytes));
        } catch (e) {
            this._state = null;
        }
    }

    _bridgeLabel(id) {
        return this._state?.bridges?.find(b => b.id === id)?.label ?? id;
    }

    _exitLabel(cc) {
        if (cc === 'auto')
            return 'Auto (global)';
        return this._state?.countries?.find(c => c.cc === cc)?.name ?? cc.toUpperCase();
    }

    _rebuildMenus() {
        this._bridgeSub.menu.removeAll();
        this._exitSub.menu.removeAll();
        const st = this._state;

        if (!st) {
            this._bridgeSub.label.text = 'Bridge';
            this._exitSub.label.text = 'Exit country';
            for (const sub of [this._bridgeSub, this._exitSub]) {
                const item = new PopupMenu.PopupMenuItem('Not set up (run: sudo peel-ctl init)');
                item.setSensitive(false);
                sub.menu.addMenuItem(item);
            }
            return;
        }

        this._bridgeSub.label.text = `Bridge: ${this._bridgeLabel(st.bridge)}`;
        this._exitSub.label.text = `Exit: ${this._exitLabel(st.exit)}`;

        for (const b of st.bridges ?? []) {
            const item = new PopupMenu.PopupMenuItem(b.label);
            item.setOrnament(b.id === st.bridge ? PopupMenu.Ornament.DOT : PopupMenu.Ornament.NONE);
            item.connect('activate', () => this._run(['set-bridge', b.id]));
            this._bridgeSub.menu.addMenuItem(item);
        }

        const auto = new PopupMenu.PopupMenuItem('Auto (global)');
        auto.setOrnament(st.exit === 'auto' ? PopupMenu.Ornament.DOT : PopupMenu.Ornament.NONE);
        auto.connect('activate', () => this._run(['set-exit', 'auto']));
        this._exitSub.menu.addMenuItem(auto);

        const haveCounts = !!st.exits_updated;
        if (!haveCounts) {
            const hint = new PopupMenu.PopupMenuItem('Live exit list not loaded yet (shows all countries)');
            hint.setSensitive(false);
            this._exitSub.menu.addMenuItem(hint);
        }
        this._exitSub.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        for (const c of st.countries ?? []) {
            // once the live list is known, only offer countries that have exits
            if (haveCounts && !(c.exits > 0) && c.cc !== st.exit)
                continue;
            const text = c.exits ? `${c.name}  (${c.exits})` : c.name;
            const item = new PopupMenu.PopupMenuItem(text);
            item.setOrnament(c.cc === st.exit ? PopupMenu.Ornament.DOT : PopupMenu.Ornament.NONE);
            item.connect('activate', () => this._run(['set-exit', c.cc]));
            this._exitSub.menu.addMenuItem(item);
        }
    }

    // ------------------------------------------------- helper process
    // Turning Tor routing OFF asks for the user's password in a small box (zenity) and runs
    // the helper with "sudo -S". Every other change uses passwordless "sudo -n".
    // The extension shows no notifications; the panel icon and menu show the result.
    _run(args) {
        // the exit list refresh runs on the side, so it never swallows a click
        if (args[0] === 'refresh-exits') {
            this._refreshExits();
            return;
        }
        if (this._busy)
            return;
        this._clearError();
        if (args[0] === 'set-mode' && args[1] === 'direct')
            this._askPassword(args);
        else
            this._exec(['sudo', '-n', TORCTL, ...args], null, args[0] === 'new-route');
    }

    _askPassword(args) {
        let ask;
        try {
            ask = Gio.Subprocess.new(
                ['zenity', '--password', '--title=Password needed to turn off Tor routing (unsafe)'],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE);
        } catch (e) {
            return;
        }
        this._busy = true;
        ask.communicate_utf8_async(null, null, (p, res) => {
            this._busy = false;
            if (this._destroyed)
                return;
            let pw = '';
            try {
                const [, out] = p.communicate_utf8_finish(res);
                if (p.get_successful())
                    pw = (out || '').replace(/\r?\n$/, '');
            } catch (e) {
                pw = '';
            }
            if (!pw)
                return;   // cancelled: nothing changes
            // -k: never reuse a cached sudo login, always check the password just typed
            this._exec(['sudo', '-k', '-S', '-p', '', TORCTL, ...args], pw + '\n');
        });
    }

    _exec(argv, input, newRoute = false) {
        let proc;
        try {
            proc = Gio.Subprocess.new(
                argv,
                Gio.SubprocessFlags.STDIN_PIPE | Gio.SubprocessFlags.STDOUT_PIPE |
                Gio.SubprocessFlags.STDERR_PIPE);
        } catch (e) {
            return;
        }
        this._busy = true;
        proc.communicate_utf8_async(input, null, (p, res) => {
            this._busy = false;
            if (this._destroyed)
                return;
            const error = this._errorOf(p, res);
            if (error)
                this._showError(error, 'action');
            else if (newRoute)
                this._startIpCheck(false, 5);
            this._reload();
        });
    }

    _reload() {
        this._loadState();
        this._syncMode();
        if (this.menu.isOpen)
            this._rebuildMenus();
    }

    _refreshExits() {
        if (this._busy || this._refreshing)
            return;
        let proc;
        try {
            proc = Gio.Subprocess.new(
                ['sudo', '-n', TORCTL, 'refresh-exits'],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE);
        } catch (e) {
            this._showError(e.message, 'refresh');
            return;
        }
        this._refreshing = true;
        proc.communicate_utf8_async(null, null, (p, res) => {
            this._refreshing = false;
            if (this._destroyed)
                return;
            const error = this._errorOf(p, res);
            // never replace or clear the message of something the user clicked
            if (this._errorFrom !== 'action') {
                if (error)
                    this._showError(error, 'refresh');
                else
                    this._clearError();
            }
            this._reload();
        });
    }

    // null if the helper succeeded, otherwise the last line it printed as an error
    _errorOf(proc, res) {
        try {
            const [, , err] = proc.communicate_utf8_finish(res);
            if (proc.get_successful())
                return null;
            const line = (err || '').trim().split('\n').pop();
            return line.slice(0, 200) || 'the helper failed';
        } catch (e) {
            return e.message;
        }
    }

    _showError(text, from) {
        this._errorFrom = from;
        this._errorItem.label.text = `Error: ${text}`;
        this._errorItem.visible = true;
    }

    _clearError() {
        this._errorFrom = null;
        this._errorItem.visible = false;
    }

    // -------------------------------------------------- panel status
    _setShown(shown) {
        this.visible = shown;
        if (this.container)
            this.container.visible = shown;
    }

    _watchNetwork() {
        NM.Client.new_async(null, (source, res) => {
            try {
                const client = NM.Client.new_finish(res);
                if (this._destroyed)
                    return;
                this._nm = client;
                this._nmStateId = this._nm.connect('notify::state',
                    () => this._updateVisibility());
                this._updateVisibility();
            } catch (e) {
                console.error(`peel: NetworkManager unavailable: ${e}`);
            }
        });
    }

    _updateVisibility() {
        if (this._destroyed || !this._nm)
            return;
        // CONNECTED_SITE (60) or CONNECTED_GLOBAL (70) = a real connection
        const online = this._nm.state >= NM.State.CONNECTED_SITE;
        this._setShown(online);
        if (!online)
            this.menu.close();
    }

    _unwatchNetwork() {
        if (this._nm && this._nmStateId)
            this._nm.disconnect(this._nmStateId);
        this._nmStateId = 0;
        this._nm = null;
    }

    _setColor(active) {
        this._torActive = active;
        this._refreshStatus();
    }

    // The icon is green only when routing is ON, the Tor service is active AND
    // check.torproject.org has confirmed that traffic really leaves through Tor.
    // While that is being checked (Tor just started, "New Tor route", routing switched back
    // on) the icon is red and the status says "connecting...".
    _refreshStatus() {
        if (this._modeItem)
            this._modeItem.label.text = this._direct || !this._torActive
                ? 'Turn on Tor routing'
                : 'Turn off Tor routing';
        const torOn = !this._direct && this._torActive;
        const wasOn = this._wasTorOn;
        this._wasTorOn = torOn;
        if (this._ipItem) {
            if (torOn && !wasOn)
                this._startIpCheck(false, 0);
            else if (!torOn && wasOn)
                this._stopIpCheck();
        }
        const state = this._ipState;
        const green = torOn && state === 'ok';
        this._icon.set_style(`color: ${green ? COLOR_ACTIVE : COLOR_INACTIVE};`);
        if (this._statusItem) {
            let text;
            if (this._direct)
                text = 'Tor: off';
            else if (!this._torActive)
                text = 'Tor: not ready';
            else if (state === 'ok')
                text = 'Tor: connected';
            else if (state === 'notor')
                text = 'Tor: not working';
            else if (state === 'failed')
                text = 'Tor: not connected';
            else
                text = 'Tor: connecting...';
            this._statusItem.label.text = text;
        }
        if (this._ipItem) {
            this._ipItem.visible = torOn;
            let t = 'IP: checking...';
            if (state === 'ok')
                t = `IP: ${this._ipValue}`;
            else if (state === 'notor')
                t = `IP: ${this._ipValue} (NOT through Tor!)`;
            else if (state === 'failed')
                t = 'IP: unavailable';
            this._ipItem.label.text = t;
        }
    }

    // ---------------------------------------------------- exit IP check
    // Asks check.torproject.org (through Tor's SOCKS port, as this user) which IP it
    // sees and whether that is a Tor exit. Never runs while Tor routing is off.
    // States: 'checking' (red, connecting) -> 'ok' (green) | 'notor' | 'failed' (red)
    _cancelIpCheck() {
        this._ipGen = (this._ipGen || 0) + 1;      // makes any answer still on its way stale
        if (this._ipTimer) {
            GLib.source_remove(this._ipTimer);
            this._ipTimer = 0;
        }
    }

    _stopIpCheck() {
        this._cancelIpCheck();
        this._ipState = 'idle';
        this._ipAt = 0;
        this._ipValue = '';
    }

    // silent = keep showing the current result until the new answer arrives
    _startIpCheck(silent, delay) {
        this._cancelIpCheck();
        this._ipTries = 0;
        if (!silent) {
            this._ipState = 'checking';
            this._ipAt = 0;
            this._refreshStatus();
        }
        if (delay > 0) {
            this._ipTimer = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, delay, () => {
                this._ipTimer = 0;
                this._runIpCheck();
                return GLib.SOURCE_REMOVE;
            });
        } else {
            this._runIpCheck();
        }
    }

    _runIpCheck() {
        if (this._destroyed || this._direct || !this._torActive)
            return;
        const gen = this._ipGen;
        let proc;
        try {
            proc = Gio.Subprocess.new(
                ['curl', '-q', '-s', '--max-time', '25', '--proto', '=https', '--tlsv1.2',
                 '--noproxy', '', '--socks5-hostname', '127.0.0.1:9050',
                 'https://check.torproject.org/api/ip'],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_SILENCE);
        } catch (e) {
            this._ipFailed(gen);
            return;
        }
        proc.communicate_utf8_async(null, null, (p, res) => {
            if (this._destroyed || gen !== this._ipGen)
                return;
            let ok = false;
            try {
                const [, out] = p.communicate_utf8_finish(res);
                if (p.get_successful()) {
                    const j = JSON.parse(out);
                    // only plain IP characters are ever put on screen
                    if (typeof j.IP === 'string' && /^[0-9a-fA-F:.]{3,45}$/.test(j.IP)) {
                        this._ipValue = j.IP;
                        this._ipState = j.IsTor === true ? 'ok' : 'notor';
                        this._ipAt = GLib.get_monotonic_time();
                        ok = true;
                    }
                }
            } catch (e) {
                ok = false;
            }
            if (ok)
                this._refreshStatus();
            else
                this._ipFailed(gen);
        });
    }

    // Tor can be "active" a little before it has finished connecting, so try again a few times
    _ipFailed(gen) {
        if (this._destroyed || gen !== this._ipGen)
            return;
        this._ipTries++;
        if (this._ipTries >= 4) {
            this._ipState = 'failed';
            this._ipAt = 0;
            this._refreshStatus();
            return;
        }
        this._ipTimer = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 15, () => {
            this._ipTimer = 0;
            this._runIpCheck();
            return GLib.SOURCE_REMOVE;
        });
    }

    _watchTorUnit() {
        Gio.DBusProxy.new_for_bus(
            Gio.BusType.SYSTEM,
            Gio.DBusProxyFlags.NONE,
            null,
            'org.freedesktop.systemd1',
            '/org/freedesktop/systemd1',
            'org.freedesktop.systemd1.Manager',
            null,
            (source, res) => {
                try {
                    this._manager = Gio.DBusProxy.new_for_bus_finish(res);
                    const reply = this._manager.call_sync(
                        'LoadUnit',
                        new GLib.Variant('(s)', [UNIT_NAME]),
                        Gio.DBusCallFlags.NONE, -1, null
                    );
                    const [path] = reply.deep_unpack();
                    this._subscribeUnit(path);
                } catch (e) {
                    this._setColor(false);
                }
            }
        );
    }

    _subscribeUnit(path) {
        Gio.DBusProxy.new_for_bus(
            Gio.BusType.SYSTEM,
            Gio.DBusProxyFlags.NONE,
            null,
            'org.freedesktop.systemd1',
            path,
            'org.freedesktop.systemd1.Unit',
            null,
            (source, res) => {
                try {
                    this._unitProxy = Gio.DBusProxy.new_for_bus_finish(res);
                    this._updateFromProxy();
                    this._propsChangedId = this._unitProxy.connect(
                        'g-properties-changed', () => this._updateFromProxy());
                } catch (e) {
                    this._setColor(false);
                }
            }
        );
    }

    _updateFromProxy() {
        const variant = this._unitProxy.get_cached_property('ActiveState');
        const state = variant ? variant.deep_unpack() : null;
        this._syncMode();
        this._setColor(state === 'active');
    }

    _unwatch() {
        if (this._unitProxy && this._propsChangedId)
            this._unitProxy.disconnect(this._propsChangedId);
        this._unitProxy = null;
        this._manager = null;
    }
});

export default class PeelExtension extends Extension {
    enable() {
        const iconPath = `${this.path}/icons/tor-onion-symbolic.svg`;
        this._button = new TorButton(iconPath);
        Main.panel.addToStatusArea(this.uuid, this._button, 0, 'right');
    }

    disable() {
        this._button?.destroy();
        this._button = null;
    }
}
