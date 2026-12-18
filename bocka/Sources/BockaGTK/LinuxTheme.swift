import CBockaGTK

enum LinuxTheme {
    static func apply() {
        bocka_apply_css(css)
    }

    static let css = """
    window.bocka {
        background: #D8D2BA;
        color: #16232A;
        font-size: 13px;
    }
    /* The plan's two widgets in a window that is not Bocka's: they carry the paper and the ink
       themselves, and the rules below that dress a control in Bocka's own window name them too. */
    .bocka-part {
        background: #D8D2BA;
        color: #16232A;
        font-size: 13px;
    }
    window.bocka headerbar {
        background: #D8D2BA;
        color: #16232A;
        border: none;
        box-shadow: none;
        min-height: 36px;
        padding: 0 8px;
    }
    window.bocka headerbar:backdrop {
        background: #D8D2BA;
    }
    window.bocka-dialog {
        background: #E1DBC5;
        color: #16232A;
        font-size: 13px;
    }
    window.bocka-picture {
        background: #D8D2BA;
        color: #16232A;
    }

    /* Panes and rules */
    .bocka-sidebar {
        background: #D8D2BA;
    }
    .bocka-content {
        background: #D8D2BA;
    }
    .bocka-detail {
        background: #E8E3CD;
    }
    .bocka-topbar {
        background: #D8D2BA;
        padding: 6px 10px 6px 10px;
    }
    .bocka-detail-topbar {
        background: #E8E3CD;
        padding: 6px 14px 6px 14px;
    }
    .bocka-paned > separator {
        background: #B3AB92;
        min-width: 2px;
        min-height: 2px;
    }
    .bocka-hairline {
        background: #C5BEA5;
        min-height: 1px;
        min-width: 1px;
    }

    /* Typography */
    .bocka-brand {
        font-weight: 600;
        font-size: 14px;
        color: #0B5E54;
    }
    .bocka-title {
        font-weight: 600;
        font-size: 15px;
        color: #16232A;
    }
    .bocka-heading {
        font-weight: 700;
        font-size: 13px;
        color: #16232A;
    }
    .bocka-section-header {
        font-weight: 600;
        font-size: 11px;
        color: #514D45;
    }
    .bocka-caption {
        font-size: 11px;
        color: #514D45;
    }
    .bocka-caption-ink {
        font-size: 11px;
        color: #16232A;
    }
    .bocka-muted {
        color: #514D45;
    }
    .bocka-error {
        color: #8C3A21;
    }
    .bocka-mono {
        font-family: monospace;
        font-size: 12.5px;
    }
    .bocka-mono-muted {
        font-family: monospace;
        font-size: 12.5px;
        color: #514D45;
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
        color: #0E7C6E;
        letter-spacing: -0.8px;
    }
    .bocka-wordmark-rest {
        font-weight: 600;
        font-size: 26px;
        color: #16232A;
        letter-spacing: -0.8px;
    }
    .bocka-wordmark-sub {
        font-weight: 500;
        font-size: 15px;
        color: #514D45;
    }

    /* Flat buttons */
    button.bocka-primary {
        padding: 4px 11px;
        min-height: 0;
        min-width: 0;
        border-radius: 7px;
        border: 1px solid #0B5E54;
        background: #0B5E54;
        background-image: none;
        box-shadow: none;
        color: #FFFFFF;
        font-size: 12px;
        font-weight: 500;
    }
    button.bocka-primary:hover {
        background: #1C6C62;
        border-color: #1C6C62;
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
        border: 1px solid #C5BEA5;
        background: #E8E3CD;
        background-image: none;
        box-shadow: none;
        color: #16232A;
        font-size: 12px;
        font-weight: 400;
    }
    button.bocka-quiet:hover {
        border-color: #B3AB92;
        background: #EFEBD9;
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
        color: #0B5E54;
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
        color: #16232A;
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
        color: #514D45;
    }
    button.bocka-icon-btn:hover {
        background: alpha(#16232A, 0.06);
    }

    /* Sidebar rows */
    .bocka-sidebar-row {
        padding: 5px 8px;
        border-radius: 6px;
        border: 1px solid transparent;
        background: transparent;
        background-image: none;
        box-shadow: none;
        color: #16232A;
    }
    .bocka-sidebar-row:hover {
        background: alpha(#E8E3CD, 0.55);
    }
    .bocka-sidebar-row.selected {
        background: #E8E3CD;
        border: 1px solid #B3AB92;
        box-shadow: inset 0 -2px 0 0 #14A08F;
    }
    .bocka-footer {
        padding: 8px 12px;
        background: #D8D2BA;
        font-size: 11px;
        font-weight: 600;
        color: #514D45;
    }

    /* Leave hover, selection and spacing to the card itself. */
    listview.bocka-rows, listview.bocka-rows > row {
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
        background: #E8E3CD;
    }
    .bocka-flat-row.selected {
        background: alpha(#14A08F, 0.14);
    }
    .bocka-flat-row.closed-row {
        opacity: 0.52;
    }
    .bocka-flat-row.drop-before {
        border-top: 2px solid #14A08F;
    }
    .bocka-flat-row.drop-after {
        border-bottom: 2px solid #14A08F;
    }
    .bocka-flat-row.drop-into {
        border: 2px solid #14A08F;
    }

    /* Badges / Tags */
    .bocka-tag {
        font-size: 11px;
        padding: 1px 6px;
        border-radius: 9px;
    }
    .bocka-tag.tag-claim {
        background: #C6D8C3;
        color: #0B5E54;
    }
    .bocka-tag.tag-held {
        background: #F1B9A0;
        color: #16232A;
    }
    .bocka-tag.tag-blocked {
        background: #DDCEB8;
        color: #8C3A21;
    }
    .bocka-tag.tag-owner {
        background: #CECDCB;
        color: #2A47BC;
    }
    .bocka-tag.tag-neutral {
        background: #C5BEA5;
        color: #514D45;
    }

    /* Answer rows */
    button.bocka-answer-row-strong {
        padding: 7px 10px;
        border-radius: 7px;
        border: 1px solid #0B5E54;
        background: #0B5E54;
        background-image: none;
        box-shadow: none;
        color: #FFFFFF;
    }
    button.bocka-answer-row-strong:hover {
        background: #1C6C62;
        border-color: #1C6C62;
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
        border: 1px solid #C5BEA5;
        background: #E8E3CD;
        background-image: none;
        box-shadow: none;
        color: #16232A;
    }
    button.bocka-answer-row-quiet:hover {
        border-color: #B3AB92;
        background: #EFEBD9;
    }
    button.bocka-answer-row-quiet:active {
        opacity: 0.78;
    }
    button.bocka-answer-row-quiet:disabled {
        opacity: 0.45;
    }
    .bocka-answer-quiet-title {
        font-weight: 600;
        color: #16232A;
    }
    .bocka-answer-quiet-why {
        font-size: 11px;
        color: #514D45;
    }

    /* Split MentionChip */
    .bocka-mention-chip {
        border-radius: 7px;
        border: 1px solid #C5BEA5;
        background: #E8E3CD;
    }
    .bocka-mention-chip:hover {
        border-color: #B3AB92;
    }
    .bocka-mention-sep {
        background: #C5BEA5;
        min-width: 1px;
        margin: 4px 0;
    }

    /* Search box & entries */
    .bocka-search-box {
        background: #E8E3CD;
        border: 1px solid #C5BEA5;
        border-radius: 6px;
        padding: 2px 6px;
    }
    .bocka-search-box:focus-within {
        border-color: #14A08F;
    }
    entry.bocka-search-entry {
        background: transparent;
        border: none;
        box-shadow: none;
        outline: none;
        color: #16232A;
        min-height: 22px;
        padding: 0 2px;
    }
    window.bocka entry, window.bocka-dialog entry, .bocka-part entry {
        background: #F4F1E4;
        color: #16232A;
        border: 1px solid #C5BEA5;
        border-radius: 6px;
        min-height: 26px;
        padding: 2px 7px;
    }
    window.bocka entry:focus-within, window.bocka-dialog entry:focus-within, .bocka-part entry:focus-within {
        border-color: #14A08F;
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
        background: #E1DBC5;
        color: #16232A;
        font-family: monospace;
        font-size: 12.5px;
        padding: 8px;
    }
    .bocka-editor-view text {
        background: #E1DBC5;
        color: #16232A;
    }
    .bocka-editor-frame {
        border: 1px solid #C5BEA5;
        border-radius: 6px;
        background: #E1DBC5;
    }

    /* Checkboxes */
    window.bocka checkbutton, .bocka-part checkbutton {
        color: #514D45;
        font-size: 11px;
    }
    window.bocka checkbutton > check, .bocka-part checkbutton > check {
        background: #E8E3CD;
        border: 1px solid #8F8770;
        border-radius: 4px;
        min-width: 14px;
        min-height: 14px;
    }
    window.bocka checkbutton > check:checked, .bocka-part checkbutton > check:checked {
        background: #0B5E54;
        border-color: #0B5E54;
        color: #FFFFFF;
    }

    /* Popover menus */
    popover.bocka-menu > contents {
        background: #E8E3CD;
        border: 1px solid #B3AB92;
        border-radius: 8px;
        padding: 4px;
        box-shadow: 0 4px 14px alpha(#16232A, 0.16);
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
        color: #16232A;
    }
    button.bocka-menu-item:hover {
        background: alpha(#14A08F, 0.16);
    }
    button.bocka-menu-item:disabled {
        opacity: 0.42;
    }
    .bocka-menu-sep {
        background: #C5BEA5;
        min-height: 1px;
        margin: 3px 4px;
    }

    /* Welcome cards */
    button.bocka-welcome-card {
        padding: 10px 12px;
        border-radius: 7px;
        border: 1px solid #C5BEA5;
        background: #E8E3CD;
        background-image: none;
        box-shadow: none;
        color: #16232A;
    }
    button.bocka-welcome-card:hover {
        border-color: #B3AB92;
        background: #EFEBD9;
    }

    /* Command palette */
    .bocka-palette-backdrop {
        background: alpha(#16232A, 0.14);
    }
    .bocka-palette-card {
        background: #E1DBC5;
        border: 1px solid #B3AB92;
        border-radius: 8px;
        box-shadow: 0 8px 28px alpha(#16232A, 0.22);
    }

    /* Pictures */
    .bocka-picture-frame {
        border: 1px solid #C5BEA5;
        border-radius: 7px;
        background: #E8E3CD;
    }
    .bocka-picture-tile {
        border: 1px solid #C5BEA5;
        border-radius: 7px;
        background: #E8E3CD;
        padding: 10px;
        color: #514D45;
        font-size: 11px;
    }

    /* Bottom bars */
    .bocka-conflict-bar {
        background: #FF7A5C;
        color: #16232A;
        padding: 5px 12px;
    }
    .bocka-status-bar {
        background: #E1DBC5;
        border-top: 1px solid #C5BEA5;
        padding: 5px 12px;
        font-size: 11px;
    }

    /* Scrollbars: the plan's own, in its windows and in its part of another app's window */
    window.bocka scrollbar slider, window.bocka-dialog scrollbar slider, window.bocka-picture scrollbar slider, .bocka-part scrollbar slider {
        background: alpha(#514D45, 0.30);
        border-radius: 4px;
        min-width: 6px;
        min-height: 6px;
    }
    window.bocka scrollbar slider:hover, window.bocka-dialog scrollbar slider:hover, window.bocka-picture scrollbar slider:hover,
    .bocka-part scrollbar slider:hover {
        background: alpha(#514D45, 0.50);
    }
    window.bocka scrollbar trough, window.bocka-dialog scrollbar trough, window.bocka-picture scrollbar trough, .bocka-part scrollbar trough {
        background: transparent;
    }
    """
}
