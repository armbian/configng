// Top bar, left, after the workspace indicator: a Show Apps button and one
// button per workspace. The current workspace is checked. An empty one is dim.
import Clutter from 'gi://Clutter';
import GObject from 'gi://GObject';
import St from 'gi://St';
import Gettext from 'gettext';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const shellText = s => Gettext.dgettext('gnome-shell', s);

function isActivation(event) {
    const type = event.type();
    if (type === Clutter.EventType.TOUCH_END)
        return true;
    if (type === Clutter.EventType.BUTTON_RELEASE)
        return event.get_button() === Clutter.BUTTON_PRIMARY;
    if (type === Clutter.EventType.KEY_RELEASE) {
        const key = event.get_key_symbol();
        return key === Clutter.KEY_Return || key === Clutter.KEY_KP_Enter || key === Clutter.KEY_space;
    }
    return false;
}

// A panel button without a menu that runs a callback on click, tap or Enter.
const ActionButton = GObject.registerClass(
class ActionButton extends PanelMenu.Button {
    _init(name, child, action) {
        super._init(0.5, name, true);
        this._action = action;
        this.add_child(child);
    }

    vfunc_event(event) {
        if (isActivation(event)) {
            this._action();
            return Clutter.EVENT_STOP;
        }
        return Clutter.EVENT_PROPAGATE;
    }
});

export default class ArmbianPanel extends Extension {
    enable() {
        this._wm = global.workspace_manager;
        this._wsButtons = [];
        this._wsSignals = [];
        this._winSignals = new Map();

        const icon = new St.Icon({icon_name: 'view-app-grid-symbolic', style_class: 'system-status-icon'});
        this._appsButton = new ActionButton(shellText('Show Apps'), icon, () => {
            if (Main.overview.visible && Main.overview.dash.showAppsButton.checked)
                Main.overview.hide();
            else
                Main.overview.showApps();
        });
        Main.panel.addToStatusArea(`${this.uuid}-apps`, this._appsButton, 1, 'left');

        this._wmSignals = [
            this._wm.connect('notify::n-workspaces', () => this._rebuild()),
            this._wm.connect('workspaces-reordered', () => this._rebuild()),
            this._wm.connect('active-workspace-changed', () => this._update()),
        ];
        this._rebuild();
    }

    disable() {
        this._wmSignals.forEach(id => this._wm.disconnect(id));
        this._wmSignals = null;
        this._clearWorkspaces();
        this._appsButton.destroy();
        this._appsButton = null;
        this._wm = null;
    }

    _clearWorkspaces() {
        this._wsSignals.forEach(([ws, id]) => ws.disconnect(id));
        this._wsSignals = [];
        this._winSignals.forEach((id, w) => w.disconnect(id));
        this._winSignals.clear();
        this._wsButtons.forEach(b => b.destroy());
        this._wsButtons = [];
    }

    _rebuild() {
        this._clearWorkspaces();
        for (let i = 0; i < this._wm.n_workspaces; i++) {
            const ws = this._wm.get_workspace_by_index(i);
            const label = new St.Label({text: `${i + 1}`, y_align: Clutter.ActorAlign.CENTER});
            const button = new ActionButton(`${i + 1}`, label, () => {
                ws.activate(global.get_current_time());
                Main.overview.hide();
            });
            button.add_style_class_name('armbian-workspace');
            button._label = label;
            button._workspace = ws;
            Main.panel.addToStatusArea(`${this.uuid}-ws${i}`, button, 2 + i, 'left');
            this._wsButtons.push(button);
            for (const signal of ['window-added', 'window-removed'])
                this._wsSignals.push([ws, ws.connect(signal, () => this._update())]);
        }
        this._update();
    }

    // A window can change skip-taskbar without a workspace signal.
    _trackWindows() {
        const windows = new Set(this._wsButtons.flatMap(b => b._workspace.list_windows()));
        for (const [w, id] of this._winSignals) {
            if (!windows.has(w)) {
                w.disconnect(id);
                this._winSignals.delete(w);
            }
        }
        for (const w of windows) {
            if (!this._winSignals.has(w))
                this._winSignals.set(w, w.connect('notify::skip-taskbar', () => this._update()));
        }
    }

    _update() {
        this._trackWindows();
        const active = this._wm.get_active_workspace();
        for (const button of this._wsButtons) {
            const ws = button._workspace;
            const used = ws.list_windows().some(w => !w.skip_taskbar && !w.is_on_all_workspaces());
            if (ws === active)
                button.add_style_pseudo_class('checked');
            else
                button.remove_style_pseudo_class('checked');
            button._label.opacity = ws === active || used ? 255 : 128;
        }
    }
}
