import CBockaGTK

enum LinuxTheme {
    static func apply() {
        bocka_apply_css(palette + css)
    }

    // A host can supply these roles at a higher CSS priority. The standalone window keeps its colors.
    private static let palette = """
    @define-color bocka_canvas #D8D2BA;
    @define-color bocka_panel #E8E3CD;
    @define-color bocka_inset #E1DBC5;
    @define-color bocka_ink #16232A;
    @define-color bocka_muted #514D45;
    @define-color bocka_rule #8F8770;
    @define-color bocka_edge #B3AB92;
    @define-color bocka_line #C5BEA5;
    @define-color bocka_accent #0B5E54;
    @define-color bocka_brand #0E7C6E;
    @define-color bocka_mark #14A08F;
    @define-color bocka_hover #1C6C62;
    @define-color bocka_blue #2A47BC;
    @define-color bocka_warning #8C3A21;
    @define-color bocka_claimed #C6D8C3;
    @define-color bocka_owner #CECDCB;
    @define-color bocka_held #F1B9A0;
    @define-color bocka_blocked #DDCEB8;
    @define-color bocka_field #EFEBD9;
    @define-color bocka_entry #F4F1E4;
    @define-color bocka_solid #0B5E54;
    @define-color bocka_sidebar #D8D2BA;
    @define-color bocka_highlight #E8E3CD;
    """

    static let css = """
    window.bocka {
        background: @bocka_canvas;
        color: @bocka_ink;
        font-size: 13px;
    }
    /* The plan's two widgets in a window that is not Bocka's: they carry the paper and the ink
       themselves, and the rules below that dress a control in Bocka's own window name them too. */
    .bocka-part {
        background: @bocka_canvas;
        color: @bocka_ink;
        font-size: 13px;
    }
    window.bocka headerbar {
        background: @bocka_canvas;
        color: @bocka_ink;
        border: none;
        box-shadow: none;
        min-height: 36px;
        padding: 0 8px;
    }
    window.bocka headerbar:backdrop {
        background: @bocka_canvas;
    }
    window.bocka-dialog {
        background: @bocka_inset;
        color: @bocka_ink;
        font-size: 13px;
    }
    window.bocka-picture {
        background: @bocka_canvas;
        color: @bocka_ink;
    }

    /* Panes and rules */
    .bocka-sidebar {
        background: @bocka_sidebar;
    }
    .bocka-content {
        background: @bocka_canvas;
    }
    .bocka-detail {
        background: @bocka_panel;
    }
    .bocka-topbar {
        background: @bocka_canvas;
        padding: 6px 10px 6px 10px;
    }
    .bocka-detail-topbar {
        background: @bocka_panel;
        padding: 6px 14px 6px 14px;
    }
    .bocka-paned > separator {
        background: @bocka_edge;
        min-width: 2px;
        min-height: 2px;
    }
    .bocka-hairline {
        background: @bocka_line;
        min-height: 1px;
        min-width: 1px;
    }

    /* Typography */
    .bocka-brand {
        font-weight: 600;
        font-size: 14px;
        color: @bocka_accent;
    }
    .bocka-title {
        font-weight: 600;
        font-size: 15px;
        color: @bocka_ink;
    }
    .bocka-heading {
        font-weight: 700;
        font-size: 13px;
        color: @bocka_ink;
    }
    .bocka-section-header {
        font-weight: 600;
        font-size: 11px;
        color: @bocka_muted;
    }
    .bocka-caption {
        font-size: 11px;
        color: @bocka_muted;
    }
    .bocka-caption-ink {
        font-size: 11px;
        color: @bocka_ink;
    }
    .bocka-muted {
        color: @bocka_muted;
    }
    .bocka-error {
        color: @bocka_warning;
    }
    .bocka-mono {
        font-family: monospace;
        font-size: 12.5px;
    }
    .bocka-mono-muted {
        font-family: monospace;
        font-size: 12.5px;
        color: @bocka_muted;
    }
    .bocka-mono-caption {
        font-family: monospace;
        font-size: 11px;
    }
    .bocka-bold {
        font-weight: 600;
    }
    .bocka-wordmark-x {
        font-weight: 600;
        font-size: 26px;
        color: @bocka_brand;
        letter-spacing: -0.8px;
    }
    .bocka-wordmark-rest {
        font-weight: 600;
        font-size: 26px;
        color: @bocka_ink;
        letter-spacing: -0.8px;
    }
    .bocka-wordmark-sub {
        font-weight: 500;
        font-size: 15px;
        color: @bocka_muted;
    }

    /* Flat buttons */
    button.bocka-primary {
        padding: 4px 11px;
        min-height: 0;
        min-width: 0;
        border-radius: 7px;
        border: 1px solid @bocka_solid;
        background: @bocka_solid;
        background-image: none;
        box-shadow: none;
        color: #FFFFFF;
        font-size: 12px;
        font-weight: 500;
    }
    button.bocka-primary:hover {
        background: @bocka_hover;
        border-color: @bocka_hover;
    }
    button.bocka-primary:active {
        opacity: 0.78;
    }
    button.bocka-primary:disabled {
        opacity: 0.45;
    }

    button.bocka-quiet {
        padding: 3px 10px;
        min-height: 0;
        min-width: 0;
        border-radius: 7px;
        border: 1px solid @bocka_line;
        background: @bocka_panel;
        background-image: none;
        box-shadow: none;
        color: @bocka_ink;
        font-size: 12px;
        font-weight: 400;
    }
    button.bocka-quiet:hover {
        border-color: @bocka_edge;
        background: @bocka_field;
    }
    button.bocka-quiet:active {
        opacity: 0.78;
    }
    button.bocka-quiet:disabled {
        opacity: 0.45;
    }

    button.bocka-link {
        padding: 3px 2px;
        min-height: 0;
        min-width: 0;
        border: none;
        border-radius: 4px;
        background: transparent;
        background-image: none;
        box-shadow: none;
        color: @bocka_accent;
        font-size: 12px;
    }
    button.bocka-link:hover {
        text-decoration: underline;
    }
    button.bocka-link:disabled {
        opacity: 0.45;
    }

    button.bocka-plain {
        padding: 0;
        min-height: 0;
        min-width: 0;
        border: none;
        background: transparent;
        background-image: none;
        box-shadow: none;
        color: @bocka_ink;
    }
    button.bocka-plain:hover {
        background: transparent;
    }
    button.bocka-icon-btn {
        padding: 3px 5px;
        min-height: 0;
        min-width: 0;
        border: none;
        border-radius: 6px;
        background: transparent;
        background-image: none;
        box-shadow: none;
        color: @bocka_muted;
    }
    button.bocka-icon-btn:hover {
        background: alpha(@bocka_ink, 0.06);
    }

    /* Sidebar rows */
    .bocka-sidebar-row {
        padding: 5px 8px;
        border-radius: 6px;
        border: 1px solid transparent;
        background: transparent;
        background-image: none;
        box-shadow: none;
        color: @bocka_ink;
    }
    .bocka-sidebar-row:hover {
        background: alpha(@bocka_panel, 0.55);
    }
    .bocka-sidebar-row.selected {
        background: @bocka_panel;
        border: 1px solid @bocka_edge;
        box-shadow: inset 0 -2px 0 0 @bocka_mark;
    }
    .bocka-footer {
        padding: 8px 12px;
        background: @bocka_canvas;
        font-size: 11px;
        font-weight: 600;
        color: @bocka_muted;
    }

    /* Leave hover, selection and spacing to the card itself. */
    listview.bocka-rows, listview.bocka-rows > row {
        color: @bocka_ink;
        background: transparent;
        padding: 0;
        margin: 0;
        border: none;
    }

    /* Flat list rows */
    .bocka-flat-row {
        padding: 5px 8px;
        border-radius: 6px;
        border: 2px solid transparent;
        background: transparent;
    }
    .bocka-flat-row:hover {
        background: @bocka_highlight;
    }
    .bocka-flat-row.selected {
        background: alpha(@bocka_mark, 0.14);
    }
    .bocka-flat-row.closed-row {
        opacity: 0.52;
    }
    .bocka-flat-row.drop-before {
        border-top: 2px solid @bocka_mark;
    }
    .bocka-flat-row.drop-after {
        border-bottom: 2px solid @bocka_mark;
    }
    .bocka-flat-row.drop-into {
        border: 2px solid @bocka_mark;
    }

    /* Badges / Tags */
    .bocka-tag {
        font-size: 11px;
        padding: 1px 6px;
        border-radius: 9px;
    }
    .bocka-tag.tag-claim {
        background: @bocka_claimed;
        color: @bocka_accent;
    }
    .bocka-tag.tag-held {
        background: @bocka_held;
        color: @bocka_ink;
    }
    .bocka-tag.tag-blocked {
        background: @bocka_blocked;
        color: @bocka_warning;
    }
    .bocka-tag.tag-owner {
        background: @bocka_owner;
        color: @bocka_blue;
    }
    .bocka-tag.tag-neutral {
        background: @bocka_line;
        color: @bocka_muted;
    }

    /* Answer rows */
    button.bocka-answer-row-strong {
        padding: 7px 10px;
        border-radius: 7px;
        border: 1px solid @bocka_solid;
        background: @bocka_solid;
        background-image: none;
        box-shadow: none;
        color: #FFFFFF;
    }
    button.bocka-answer-row-strong:hover {
        background: @bocka_hover;
        border-color: @bocka_hover;
    }
    button.bocka-answer-row-strong:active {
        opacity: 0.78;
    }
    button.bocka-answer-row-strong:disabled {
        opacity: 0.45;
    }
    .bocka-answer-strong-title {
        font-weight: 600;
        color: #FFFFFF;
    }
    .bocka-answer-strong-why {
        font-size: 11px;
        color: alpha(#FFFFFF, 0.86);
    }
    .bocka-answer-rec-pill {
        font-size: 11px;
        color: #FFFFFF;
        background: alpha(#FFFFFF, 0.18);
        border-radius: 9px;
        padding: 1px 6px;
    }

    button.bocka-answer-row-quiet {
        padding: 7px 10px;
        border-radius: 7px;
        border: 1px solid @bocka_line;
        background: @bocka_panel;
        background-image: none;
        box-shadow: none;
        color: @bocka_ink;
    }
    button.bocka-answer-row-quiet:hover {
        border-color: @bocka_edge;
        background: @bocka_field;
    }
    button.bocka-answer-row-quiet:active {
        opacity: 0.78;
    }
    button.bocka-answer-row-quiet:disabled {
        opacity: 0.45;
    }
    .bocka-answer-quiet-title {
        font-weight: 600;
        color: @bocka_ink;
    }
    .bocka-answer-quiet-why {
        font-size: 11px;
        color: @bocka_muted;
    }

    /* Split MentionChip */
    .bocka-mention-chip {
        border-radius: 7px;
        border: 1px solid @bocka_line;
        background: @bocka_panel;
    }
    .bocka-mention-chip:hover {
        border-color: @bocka_edge;
    }
    .bocka-mention-sep {
        background: @bocka_line;
        min-width: 1px;
        margin: 4px 0;
    }

    /* Search box & entries */
    .bocka-search-box {
        background: @bocka_panel;
        border: 1px solid @bocka_line;
        border-radius: 6px;
        padding: 2px 6px;
    }
    .bocka-search-box:focus-within {
        border-color: @bocka_mark;
    }
    entry.bocka-search-entry {
        background: transparent;
        border: none;
        box-shadow: none;
        outline: none;
        color: @bocka_ink;
        min-height: 22px;
        padding: 0 2px;
    }
    window.bocka entry, window.bocka-dialog entry, .bocka-part entry {
        background: @bocka_entry;
        color: @bocka_ink;
        border: 1px solid @bocka_line;
        border-radius: 6px;
        min-height: 26px;
        padding: 2px 7px;
    }
    window.bocka entry:focus-within, window.bocka-dialog entry:focus-within, .bocka-part entry:focus-within {
        border-color: @bocka_mark;
        outline: none;
    }
    window.bocka entry.bocka-search-entry, .bocka-part entry.bocka-search-entry {
        background: transparent;
        border: none;
        padding: 0 2px;
        min-height: 22px;
    }
    window.bocka entry.bocka-palette-entry, .bocka-part entry.bocka-palette-entry {
        background: transparent;
        border: none;
        font-size: 14px;
        font-weight: 500;
        padding: 10px 12px;
        min-height: 28px;
    }
    .bocka-editor-view {
        background: @bocka_inset;
        color: @bocka_ink;
        font-family: monospace;
        font-size: 12.5px;
        padding: 8px;
    }
    .bocka-editor-view text {
        background: @bocka_inset;
        color: @bocka_ink;
    }
    .bocka-editor-frame {
        border: 1px solid @bocka_line;
        border-radius: 6px;
        background: @bocka_inset;
    }

    /* Checkboxes */
    window.bocka checkbutton, .bocka-part checkbutton {
        color: @bocka_muted;
        font-size: 11px;
    }
    window.bocka checkbutton > check, .bocka-part checkbutton > check {
        background: @bocka_panel;
        border: 1px solid @bocka_rule;
        border-radius: 4px;
        min-width: 14px;
        min-height: 14px;
    }
    window.bocka checkbutton > check:checked, .bocka-part checkbutton > check:checked {
        background: @bocka_solid;
        border-color: @bocka_solid;
        color: #FFFFFF;
    }

    /* Popover menus */
    popover.bocka-menu > contents {
        background: @bocka_panel;
        border: 1px solid @bocka_edge;
        border-radius: 8px;
        padding: 4px;
        box-shadow: 0 4px 14px alpha(@bocka_ink, 0.16);
    }
    /* The margin is said here, and not left to the theme: the theme gives a button under a header bar
       a margin above and below, the plan's bar is a header bar only in the plan's own window, and the
       menu must look the same in another app's. */
    button.bocka-menu-item {
        padding: 4px 10px;
        margin: 0;
        min-height: 0;
        border: none;
        border-radius: 5px;
        background: transparent;
        background-image: none;
        box-shadow: none;
        color: @bocka_ink;
    }
    button.bocka-menu-item:hover {
        background: alpha(@bocka_mark, 0.16);
    }
    button.bocka-menu-item:disabled {
        opacity: 0.42;
    }
    .bocka-menu-sep {
        background: @bocka_line;
        min-height: 1px;
        margin: 3px 4px;
    }

    /* Welcome cards */
    button.bocka-welcome-card {
        padding: 10px 12px;
        border-radius: 7px;
        border: 1px solid @bocka_line;
        background: @bocka_panel;
        background-image: none;
        box-shadow: none;
        color: @bocka_ink;
    }
    button.bocka-welcome-card:hover {
        border-color: @bocka_edge;
        background: @bocka_field;
    }

    /* Command palette */
    .bocka-palette-backdrop {
        background: alpha(@bocka_ink, 0.14);
    }
    .bocka-palette-card {
        background: @bocka_inset;
        border: 1px solid @bocka_edge;
        border-radius: 8px;
        box-shadow: 0 8px 28px alpha(@bocka_ink, 0.22);
    }

    /* Pictures */
    .bocka-picture-frame {
        border: 1px solid @bocka_line;
        border-radius: 7px;
        background: @bocka_panel;
    }
    .bocka-picture-tile {
        border: 1px solid @bocka_line;
        border-radius: 7px;
        background: @bocka_panel;
        padding: 10px;
        color: @bocka_muted;
        font-size: 11px;
    }

    /* Bottom bars */
    .bocka-conflict-bar {
        background: #FF7A5C;
        color: #16232A;
        padding: 5px 12px;
    }
    .bocka-status-bar {
        background: @bocka_inset;
        border-top: 1px solid @bocka_line;
        padding: 5px 12px;
        font-size: 11px;
    }

    /* Scrollbars: the plan's own, in its windows and in its part of another app's window */
    window.bocka scrollbar slider, window.bocka-dialog scrollbar slider, window.bocka-picture scrollbar slider, .bocka-part scrollbar slider {
        background: alpha(@bocka_muted, 0.30);
        border-radius: 4px;
        min-width: 6px;
        min-height: 6px;
    }
    window.bocka scrollbar slider:hover, window.bocka-dialog scrollbar slider:hover, window.bocka-picture scrollbar slider:hover,
    .bocka-part scrollbar slider:hover {
        background: alpha(@bocka_muted, 0.50);
    }
    window.bocka scrollbar trough, window.bocka-dialog scrollbar trough, window.bocka-picture scrollbar trough, .bocka-part scrollbar trough {
        background: transparent;
    }
    """
}
