// user/apps/terminal/terminal.asm — Standalone Native Hydro Multi-Inner-Window Terminal.app (EXE1, Dual-Arch, 100% PIC, Strict W^X)
// Handles (Spec 14 §5):
//   Slot 0..2: Self Proc / VmSpace / Job
//   Slot 3:    HANDLE_WINDOW       (ChannelEnd to porygon.exe)
//   Slot 4:    HANDLE_FONTS        (RO VmObj of fonts.glyf)
//   Slot 5:    HANDLE_ICONS        (RO VmObj of icons.vpk / core_icons.vpk)
//   Slot 7:    HANDLE_SHELL_IO     (optional legacy ByteStream fallback)
//   Slot 9:    HANDLE_SHELL_BROKER (optional scoped ChannelEnd to emerald.exe for per-tab/per-pane real shell.exe sessions)
//   Slot 10:   HANDLE_LAUNCH_ARGS  (optional RO "LARG" VmObj for initial `cd <dir>`)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/sys_types.asm" as sys
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/toml.asm" as toml
import "std/unicode.asm" as unicode
import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "std/enc/codec.asm" as codec
import "std/gfx/png.asm" as png
import "std/tui/vt.asm" as vt
import "user/lib/system_calls.asm" as usys
import "user/lib/console_messages.asm" as pcon
import "user/lib/storage.asm" as storage
import "user/gfs/protocol/storage_protocol.asm" as sproto
import "user/lib/shell_config.asm" as shcfg
import "user/apps/terminal/config.asm" as tcfg
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/motion.asm" as motion
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/vex/vector.asm" as vector
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window
import "user/lib/emerald/menu.asm" as gmenu
import "user/lib/emerald/runtime.asm" as rt
import "user/emerald/common/panel_ui.asm" as ui
import "user/lib/milotic/types.asm" as mtypes
import "user/lib/milotic/render_sink.asm" as msink
import "user/lib/milotic/uiml.asm" as muiml
import "user/lib/milotic/css.asm" as mcss
import "user/lib/milotic/layout.asm" as mlay
import "user/lib/milotic/desktop_preview.asm" as mprev
import "user/lib/milotic/render.asm" as mren
import "user/lib/milotic/milotic.asm" as milotic
import "user/apps/terminal/terminal_core.asm" as core
import "user/apps/terminal/term_chrome.asm" as tchrome

export _start

// ============================================================================
// Constants & Runtime State Layout
// ============================================================================

HANDLE_SHELL_IO     = (1 << 16) | 7
HANDLE_STORAGE      = (1 << 16) | 8
HANDLE_SHELL_BROKER = (1 << 16) | 9

KEY_WINDOW          = 1
KEY_PREFS_WIN       = 2
KEY_ZOOM_TIMER      = 3
KEY_ALT_BADGE_TIMER = 4
KEY_ANIM_TIMER      = 5
KEY_PANE_IO_BASE    = 16                    // 16..31: per-pane ByteStream SIG_READABLE | SIG_PEER_CLOSED

ANIM_FRAME_NS       = 16000000
NS_PER_MS           = 1000000
FONT_CACHE_BYTES    = 262144                // >= font.MIN_CACHE_BYTES (192,512 B)
VEC_SCRATCH_BYTES   = 524288                // 512 KiB VEX icon rasterizer scratch
PANE_ALT_OFF        = 0x28000               // 160 * 64 * 16 B
PANE_SB_OFF         = 0x50000               // cells + alt_cells

struct RuntimeState, layout=c
    pool:             rt.SurfacePool        // +0x000 (376 B)
    port_h:           u64                   // +0x170 master event Port (capacity 64)
    broker_port_h:    u64                   // +0x178 private 1-slot Port for synchronous spawn_shell RPCs
    fonts_va:         u64                   // +0x180
    fonts_map_len:    u64                   // +0x188
    icons_va:         u64                   // +0x190
    icons_map_len:    u64                   // +0x198
    zoom_timer:       rt.AnimTimer          // +0x1A0 (24 B)
    alt_timer:        rt.AnimTimer          // +0x1B8 (24 B)
    anim_timer:       rt.AnimTimer          // +0x1D0 (24 B)
    config_serial:    u32                   // +0x1E8
    has_fonts:        u32                   // +0x1EC
    has_broker:       u32                   // +0x1F0
    has_legacy_shell: u32                   // +0x1F4
    should_exit:      u32                   // +0x1F8
    _pad_exit:        u32                   // +0x1FC
    custom_font_vmo:  u64                   // +0x200
    custom_font_va:   u64                   // +0x208
    custom_font_mlen: u64                   // +0x210
    fs_port_h:        u64                   // +0x218 private storage RPC port
    has_storage:      u32                   // +0x220
    _pad_stor:        u32                   // +0x224
    prefs_pool:       rt.SurfacePool        // +0x230 (376 B, independent frame_pending credit!)
    prefs_win_ch:     u64                   // +0x3A8 secondary OS Preferences window ChannelEnd (0 if closed)
    prefs_cfg_serial: u32                   // +0x3B0
    _pad_prefs:       u32                   // +0x3B4
end
assert RuntimeState.SIZE == 0x3B8
assert RuntimeState.ALIGN == 8

// ============================================================================
// Read-Only Data & BSS (On-Demand Per-Pane VMOs -> Compact Static BSS!)
// ============================================================================

region rodata, alloc, align=8
    str_init_title:  byte "Terminal", 0
    str_prefs_title: byte "Terminal Preferences", 0
    str_app_id:      byte "ruby.terminal", 0
    str_bp_start:    byte 0x1B, "[200~", 0
    str_bp_end:      byte 0x1B, "[201~", 0
    str_spawn_shell:    byte "spawn_shell", 0
    str_new_window:     byte "new_window", 0
    str_settings_dir:   byte "Settings", 0
    str_term_dir_name:  byte "Terminal", 0
    str_term_dir_path:  byte "Settings/Terminal", 0
    str_term_toml_path: byte "Settings/Terminal/config.toml", 0
    str_shell_toml_p:   byte "Settings/shell.toml", 0
    // Global Menu strings (Terminal / Shell / Edit / View / Window / Help)
    sm_term:     byte "Terminal"
    sm_about:    byte "About Terminal"
    sm_prefs:    byte "Preferences..."
    sm_sc_prefs: byte "Ctrl+,"
    sm_sc_min:   byte "Ctrl+M"
    sm_quit:     byte "Quit Terminal"
    sm_sc_quit:  byte "Ctrl+Q"
    sm_shell:    byte "Shell"
    sm_newwin:   byte "New Window"
    sm_sc_nwin:  byte "Ctrl+Shift+N"
    sm_newtab:   byte "New Tab"
    sm_sc_ntab:  byte "Ctrl+Shift+T"
    sm_splith:   byte "Split Horizontally"
    sm_sc_splh:  byte "Ctrl+Shift+O"
    sm_splitv:   byte "Split Vertically"
    sm_sc_splv:  byte "Ctrl+Shift+E"
    sm_clspane:  byte "Close Pane"
    sm_clstab:   byte "Close Tab"
    sm_sc_ctab:  byte "Ctrl+Shift+W"
    sm_clswin:   byte "Close Window"
    sm_edit:     byte "Edit"
    sm_copy:     byte "Copy"
    sm_sc_copy:  byte "Ctrl+Shift+C"
    sm_paste:    byte "Paste"
    sm_sc_paste: byte "Ctrl+Shift+V"
    sm_selall:   byte "Select All"
    sm_find:     byte "Find..."
    sm_sc_find:  byte "Ctrl+Shift+F"
    sm_clear:    byte "Clear Scrollback"
    sm_sc_clr:   byte "Ctrl+Shift+K"
    sm_view:     byte "View"
    sm_zin:      byte "Zoom In"
    sm_sc_zin:   byte "Ctrl++"
    sm_zout:     byte "Zoom Out"
    sm_sc_zout:  byte "Ctrl+-"
    sm_zrst:     byte "Actual Size"
    sm_sc_zrst:  byte "Ctrl+0"
    sm_full:     byte "Toggle Maximize"
    sm_sc_full:  byte "F11"
    sm_win:      byte "Window"
    sm_min:      byte "Minimize"
    sm_max:      byte "Maximize / Restore"
    sm_help:     byte "Help"
    sm_thelp:    byte "Terminal Help"
    sm_sc_help:  byte "F1"

    sys_css_start:
        incbin "user/lib/milotic/styles/system.css"
    sys_css_end:
    term_uiml_start:
        incbin "user/apps/terminal/view.uiml"
    term_uiml_end:
    term_prefs_uiml_start:
        incbin "user/apps/terminal/prefs.uiml"
    term_prefs_uiml_end:
    term_css_start:
        incbin "user/apps/terminal/style.css"
    term_css_end:

    emit unicode.rodata
    emit deflate.rodata
    emit codec.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vector.rodata
    emit shcfg.rodata
    emit tcfg.rodata
    emit ui.rodata
    emit mtypes.rodata
    emit msink.rodata
    emit muiml.rodata
    emit mcss.rodata
    emit mlay.rodata
    emit mprev.rodata
    emit mren.rodata
    emit milotic.rodata
    emit core.rodata
    emit tchrome.rodata
end

region bss, write, nobits, align=16
    rstate:          reserve u8[RuntimeState.SIZE]
    render_res:      reserve u8[core.RenderResources.SIZE]
    term_state:      reserve u8[core.State.SIZE]
    term_chrome:     reserve u8[tchrome.TermChrome.SIZE]
    term_ui_tree:    reserve u8[mtypes.Tree.SIZE]
    term_ui_sheet:   reserve u8[mtypes.Stylesheet.SIZE]
    term_ui_nodes:   reserve u8[mtypes.Node.SIZE * tchrome.TERM_UI_NODES]
    term_ui_strings: reserve u8[tchrome.TERM_UI_STRINGS]
    term_ui_rules:   reserve u8[mtypes.CssRule.SIZE * tchrome.TERM_UI_RULES]
    term_ui_decls:   reserve u8[mtypes.StyleDecl.SIZE * tchrome.TERM_UI_DECLS]
    term_ui_tracks:  reserve u8[mtypes.GridTrack.SIZE * tchrome.TERM_UI_TRACKS]
    term_prefs:         reserve u8[tchrome.TermPrefs.SIZE]
    term_prefs_tree:    reserve u8[mtypes.Tree.SIZE]
    term_prefs_nodes:   reserve u8[mtypes.Node.SIZE * tchrome.TERM_PREFS_NODES]
    term_prefs_strings: reserve u8[tchrome.TERM_PREFS_STRINGS]
    pane_vmo:        reserve u64[core.MAX_PANES]
    pane_va:         reserve u64[core.MAX_PANES]
    pane_io:         reserve u64[core.MAX_PANES]
    pane_ctl:        reserve u64[core.MAX_PANES]
    pane_last_dims:  reserve u32[core.MAX_PANES]
    font_svc:        reserve u8[font.Service.SIZE]
    font_cache:      reserve u8[FONT_CACHE_BYTES]
    vec_scratch:     reserve u8[VEC_SCRATCH_BYTES]
    open_req:        reserve u8[proto.OpenRequest.SIZE]
    ev_rx_buf:       reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle:       reserve u64[1]
    port_evs:        reserve u8[16 * ipc.PortEvent.SIZE]
    shell_rx_buf:    reserve u8[2048]
    key_tx_buf:      reserve u8[64]
    clip_buf:        reserve u8[1024]
    damage_rects:    reserve u8[proto.MAX_DAMAGE_RECTS * proto.DamageRect.SIZE]
    pair_ends:       reserve u64[2]
    broker_grants:   reserve u8[2 * sys.HandleGrant.SIZE]
    chan_desc:       reserve u8[ipc.ChanMsgDesc.SIZE]
    ctl_frame:       reserve u8[pcon.ConCtrlFrame.SIZE]
    toml_io_buf:     reserve u8[16384]
    gm_builder:      reserve u8[gmenu.MenuBuilder.SIZE]
    gm_secs:         reserve u8[8 * proto.GlobalMenuSection.SIZE]
    gm_items:        reserve u8[48 * proto.GlobalMenuItem.SIZE]
    gm_strs:         reserve u8[1536]
    gm_out:          reserve u8[2560]
    synth_key_ev:    reserve u8[proto.KeyEvent.SIZE]
end

// ============================================================================
// Machine-Checked Dual-Arch Routine Contracts (100% Coverage)
// ============================================================================

contract init_assets
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract load_persisted_configs
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract ensure_settings_dirs
    inputs    none
    outputs   abi.ret0
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 7168
    stack_net 0
end

contract sync_config_saves
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 8192
    stack_net 0
end

contract request_new_window
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract send_pane_ctrl
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract teardown_pane
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 384
    stack_net 0
end

contract spawn_pane_shell
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract sync_pane_resizes
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 384
    stack_net 0
end

contract sync_pane_lifecycle
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 768
    stack_net 0
end

contract flush_frame
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 4096
    stack_net 0
end

contract write_pane_raw
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 192
    stack_net 0
end

contract write_active_shell
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 384
    stack_net 0
end

contract sync_cursor
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract cancel_timer
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract arm_timer
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract ensure_anim_timer
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 256
    stack_net 0
end

contract commit_staged_paste
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 640
    stack_net 0
end

contract dispatch_outcome
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 9216
    stack_net 0
end

contract drain_pane_stream
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 4608
    stack_net 0
end

contract send_launch_cd
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract handle_drop_payload
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 1024
    stack_net 0
end

contract handle_window_event
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 11264
    stack_net 0
end

contract publish_global_menu
    inputs    abi.arg0
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 4352
    stack_net 0
end

contract open_prefs_window
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 4864
    stack_net 0
end

contract close_prefs_window
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 512
    stack_net 0
end

contract flush_prefs_frame
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 4096
    stack_net 0
end

contract dispatch_menu_action
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 10240
    stack_net 0
end

contract handle_prefs_event
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 11264
    stack_net 0
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // publish_global_menu(chan_h) — registers Terminal's complete native macOS-style Global Menu ("GMNU" v1)
    align 4
    publish_global_menu:
        do
            let b @ abi.s0, chan_h @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                chan_h := a0
                addr @b, gm_builder
                addr @t0, gm_secs
                mem64[b + gmenu.MenuBuilder.sections_ptr] = t0
                t0 = 8
                mem32[b + gmenu.MenuBuilder.sections_cap] = t0:32
                addr @t0, gm_items
                mem64[b + gmenu.MenuBuilder.items_ptr] = t0
                t0 = 48
                mem32[b + gmenu.MenuBuilder.items_cap] = t0:32
                addr @t0, gm_strs
                mem64[b + gmenu.MenuBuilder.strings_ptr] = t0
                movi @t0, 1536
                mem32[b + gmenu.MenuBuilder.strings_cap] = t0:32
                a0 := b
                invoke gmenu.builder_reset

                // 1. Terminal (bold primary app menu)
                a0 := b
                addr @a1, sm_term
                a2 = 8
                a3 = proto.MENU_SEC_APP_TITLE
                invoke gmenu.builder_begin_menu
                a0 := b
                a1 = proto.MENU_ACT_ABOUT
                addr @a2, sm_about
                a3 = 14
                a4 = 0
                movi @a5, (proto.MENU_ITEM_ENABLED << 32)
                invoke gmenu.builder_add_item
                a0 := b
                invoke gmenu.builder_add_separator
                a0 := b
                a1 = proto.MENU_ACT_PREFERENCES
                addr @a2, sm_prefs
                a3 = 14
                addr @a4, sm_sc_prefs
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 6)
                invoke gmenu.builder_add_item
                a0 := b
                invoke gmenu.builder_add_separator
                a0 := b
                a1 = proto.MENU_ACT_QUIT
                addr @a2, sm_quit
                a3 = 13
                addr @a4, sm_sc_quit
                movi @a5, (((proto.MENU_ITEM_ENABLED | proto.MENU_ITEM_DESTRUCTIVE) << 32) | 6)
                invoke gmenu.builder_add_item

                // 2. Shell
                a0 := b
                addr @a1, sm_shell
                a2 = 5
                a3 = 0
                invoke gmenu.builder_begin_menu
                a0 := b
                a1 = proto.MENU_ACT_NEW_WINDOW
                addr @a2, sm_newwin
                a3 = 10
                addr @a4, sm_sc_nwin
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_NEW_TAB
                addr @a2, sm_newtab
                a3 = 7
                addr @a4, sm_sc_ntab
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item
                a0 := b
                invoke gmenu.builder_add_separator
                a0 := b
                a1 = proto.MENU_ACT_CUSTOM_BASE + 3
                addr @a2, sm_splith
                a3 = 18
                addr @a4, sm_sc_splh
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_CUSTOM_BASE + 4
                addr @a2, sm_splitv
                a3 = 16
                addr @a4, sm_sc_splv
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_CUSTOM_BASE + 5
                addr @a2, sm_clspane
                a3 = 10
                a4 = 0
                movi @a5, (proto.MENU_ITEM_ENABLED << 32)
                invoke gmenu.builder_add_item
                a0 := b
                invoke gmenu.builder_add_separator
                a0 := b
                a1 = proto.MENU_ACT_CUSTOM_BASE + 1
                addr @a2, sm_clstab
                a3 = 9
                addr @a4, sm_sc_ctab
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_CLOSE_WINDOW
                addr @a2, sm_clswin
                a3 = 12
                a4 = 0
                movi @a5, (proto.MENU_ITEM_ENABLED << 32)
                invoke gmenu.builder_add_item

                // 3. Edit
                a0 := b
                addr @a1, sm_edit
                a2 = 4
                a3 = 0
                invoke gmenu.builder_begin_menu
                a0 := b
                a1 = proto.MENU_ACT_COPY
                addr @a2, sm_copy
                a3 = 4
                addr @a4, sm_sc_copy
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_PASTE
                addr @a2, sm_paste
                a3 = 5
                addr @a4, sm_sc_paste
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_SELECT_ALL
                addr @a2, sm_selall
                a3 = 10
                a4 = 0
                movi @a5, (proto.MENU_ITEM_ENABLED << 32)
                invoke gmenu.builder_add_item
                a0 := b
                invoke gmenu.builder_add_separator
                a0 := b
                a1 = proto.MENU_ACT_FIND
                addr @a2, sm_find
                a3 = 7
                addr @a4, sm_sc_find
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_CUSTOM_BASE + 2
                addr @a2, sm_clear
                a3 = 16
                addr @a4, sm_sc_clr
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 12)
                invoke gmenu.builder_add_item

                // 4. View
                a0 := b
                addr @a1, sm_view
                a2 = 4
                a3 = 0
                invoke gmenu.builder_begin_menu
                a0 := b
                a1 = proto.MENU_ACT_ZOOM_IN
                addr @a2, sm_zin
                a3 = 7
                addr @a4, sm_sc_zin
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 6)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_ZOOM_OUT
                addr @a2, sm_zout
                a3 = 8
                addr @a4, sm_sc_zout
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 6)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_ZOOM_RESET
                addr @a2, sm_zrst
                a3 = 11
                addr @a4, sm_sc_zrst
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 6)
                invoke gmenu.builder_add_item
                a0 := b
                invoke gmenu.builder_add_separator
                a0 := b
                a1 = proto.MENU_ACT_FULLSCREEN
                addr @a2, sm_full
                a3 = 15
                addr @a4, sm_sc_full
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 3)
                invoke gmenu.builder_add_item

                // 5. Window
                a0 := b
                addr @a1, sm_win
                a2 = 6
                a3 = 0
                invoke gmenu.builder_begin_menu
                a0 := b
                a1 = proto.MENU_ACT_MINIMIZE
                addr @a2, sm_min
                a3 = 8
                addr @a4, sm_sc_min
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 6)
                invoke gmenu.builder_add_item
                a0 := b
                a1 = proto.MENU_ACT_ZOOM_WINDOW
                addr @a2, sm_max
                a3 = 18
                a4 = 0
                movi @a5, (proto.MENU_ITEM_ENABLED << 32)
                invoke gmenu.builder_add_item
                a0 := b
                invoke gmenu.builder_add_separator
                a0 := b
                a1 = proto.MENU_ACT_CLOSE_WINDOW
                addr @a2, sm_clswin
                a3 = 12
                a4 = 0
                movi @a5, (proto.MENU_ITEM_ENABLED << 32)
                invoke gmenu.builder_add_item

                // 6. Help
                a0 := b
                addr @a1, sm_help
                a2 = 4
                a3 = 0
                invoke gmenu.builder_begin_menu
                a0 := b
                a1 = proto.MENU_ACT_HELP
                addr @a2, sm_thelp
                a3 = 13
                addr @a4, sm_sc_help
                movi @a5, ((proto.MENU_ITEM_ENABLED << 32) | 2)
                invoke gmenu.builder_add_item

                a0 := b
                addr @a1, gm_out
                movi @a2, 2560
                invoke gmenu.builder_finish
                if r0 >u 0 then
                    a2 := r0
                    a0 := chan_h
                    addr @a1, gm_out
                    invoke window.set_menu
                end
            end
            ret
        end

    // open_prefs_window() — lazily opens or focuses the genuine second OS Preferences window via MSG_CREATE_WINDOW
    align 4
    open_prefs_window:
        do
            let pch @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                addr @t0, rstate
                pch = mem64[t0 + RuntimeState.prefs_win_ch]
                if pch ~= 0 then
                    // Already open -> raise & focus existing Preferences window (never open duplicate!)
                    a0 := pch
                    a1 = proto.REQUEST_RESTORE
                    invoke window.request_state
                    goto .done
                end

                movi @a0, proto.HANDLE_WINDOW
                invoke window.create_window
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 == 0 then
                    goto .done
                end
                pch := r0

                // Zero prefs_pool & save handle
                addr @t0, rstate
                t0 += RuntimeState.prefs_pool
                a0 = 0
                t1 = 0
                while a0 <u rt.SurfacePool.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                addr @t0, rstate
                mem64[t0 + RuntimeState.prefs_win_ch] = pch
                t1 = 0
                mem32[t0 + RuntimeState.prefs_cfg_serial] = t1:32

                // Bind prefs_win_ch to master port_h with distinct KEY_PREFS_WIN
                a1 = mem64[t0 + RuntimeState.port_h]
                a0 = sc.SYS_PORT_BIND
                a2 := pch
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = KEY_PREFS_WIN
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    invoke close_prefs_window
                    goto .done
                end

                // Open 720x540 pt resizable pure-CSD Preferences window
                addr @a1, open_req
                a0 = 0
                t0 = 0
                while a0 <u proto.OpenRequest.SIZE do
                    mem64[a1 + a0] = t0
                    a0 += 8
                end
                t0 = proto.ROLE_WINDOW
                mem32[a1 + proto.OpenRequest.role] = t0:32
                t0 = 6
                mem32[a1 + proto.OpenRequest.corner_radius] = t0:32
                t0 = core.PREFS_WIN_W_PT
                mem32[a1 + proto.OpenRequest.width] = t0:32
                t0 = core.PREFS_WIN_H_PT
                mem32[a1 + proto.OpenRequest.height] = t0:32
                t0 = core.PREFS_MIN_W_PT
                mem32[a1 + proto.OpenRequest.min_width] = t0:32
                t0 = core.PREFS_MIN_H_PT
                mem32[a1 + proto.OpenRequest.min_height] = t0:32
                t0 = proto.FLAG_RESIZABLE | proto.FLAG_MAXIMIZABLE | proto.FLAG_CLOSABLE | proto.FLAG_PREMUL_ALPHA | proto.FLAG_ROUNDED_CLIP
                mem32[a1 + proto.OpenRequest.surface_flags] = t0:32
                t0 = 20
                mem32[a1 + proto.OpenRequest.title_len] = t0:32
                t0 = 13
                mem32[a1 + proto.OpenRequest.app_id_len] = t0:32

                addr @a2, str_prefs_title
                a3 := a1
                a3 += proto.OpenRequest.title
                a0 = 0
                while a0 <u 20 do
                    t0 = mem8[a2 + a0]
                    mem8[a3 + a0] = t0
                    a0 += 1
                end

                addr @a2, str_app_id
                a3 := a1
                a3 += proto.OpenRequest.app_id
                a0 = 0
                while a0 <u 13 do
                    t0 = mem8[a2 + a0]
                    mem8[a3 + a0] = t0
                    a0 += 1
                end

                a0 := pch
                invoke window.open

                a0 := pch
                invoke publish_global_menu

                addr @t0, term_state
                movi @t1, core.State.prefs_open
                a0 = 1
                mem8[t0 + t1] = a0
                movi @t1, core.State.prefs_dirty
                mem8[t0 + t1] = a0
                movi @t1, core.State.prefs_hover
                movi @a0, 0xFFFFFFFF
                mem32[t0 + t1] = a0:32
            .done:
            end
            ret
        end

    // close_prefs_window() — cleanly unbinds, closes prefs_win_ch & frees its SurfacePool VMO
    align 4
    close_prefs_window:
        do
            let pch @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, align 16
                addr @t0, rstate
                pch = mem64[t0 + RuntimeState.prefs_win_ch]
                t1 = 0
                mem64[t0 + RuntimeState.prefs_win_ch] = t1
                mem32[t0 + RuntimeState.prefs_cfg_serial] = t1:32

                if pch ~= 0 then
                    a0 := pch
                    invoke window.close

                    addr @t0, rstate
                    a1 = mem64[t0 + RuntimeState.port_h]
                    if a1 ~= 0 then
                        a0 = sc.SYS_PORT_BIND
                        a2 := pch
                        a3 = 0
                        a4 = KEY_PREFS_WIN
                        a5 = ipc.PORT_BIND_UNBIND
                        invoke usys.u_syscall5
                    end

                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := pch
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                addr @t0, rstate
                a0 = mem64[t0 + RuntimeState.prefs_pool + rt.SurfacePool.vmo_h]
                a1 = mem64[t0 + RuntimeState.prefs_pool + rt.SurfacePool.vmo_va]
                a2 = mem64[t0 + RuntimeState.prefs_pool + rt.SurfacePool.vmo_bytes]
                if a0 ~= 0 then
                    invoke rt.free_vmo
                end
                addr @a0, rstate
                a0 += RuntimeState.prefs_pool
                invoke rt.retire_old_pool

                addr @t0, rstate
                t0 += RuntimeState.prefs_pool
                a0 = 0
                t1 = 0
                while a0 <u rt.SurfacePool.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end

                addr @t0, term_state
                movi @t1, core.State.prefs_open
                a0 = 0
                mem8[t0 + t1] = a0
                movi @t1, core.State.prefs_dirty
                mem8[t0 + t1] = a0
                movi @t1, core.State.prefs_focused
                mem32[t0 + t1] = a0:32
                movi @t1, core.State.prefs_hover
                movi @a0, 0xFFFFFFFF
                mem32[t0 + t1] = a0:32
            end
            ret
        end

    // flush_prefs_frame() — repaints & presents the independent Preferences OS window using its own SurfacePool
    align 4
    flush_prefs_frame:
        do
            let pch @ abi.s0, slot_i @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rstate
            t1 = mem64[t0 + RuntimeState.prefs_win_ch]
            if t1 == 0 then
                ret
            end
            t1 = mem64[t0 + RuntimeState.prefs_pool + rt.SurfacePool.vmo_va]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, locals(surf: u8[blit.BlitSurface.SIZE]), align 16
                addr @a0, term_prefs
                addr @a1, term_state
                addr @t0, render_res
                a2 = mem64[t0 + core.RenderResources.fonts]
                invoke tchrome.prefs_sync

                addr @t0, rstate
                pch = mem64[t0 + RuntimeState.prefs_win_ch]
                t1:32 = mem32[t0 + RuntimeState.prefs_pool + rt.SurfacePool.fresh_pool]
                if t1:32 == 0 then
                    addr @a0, term_prefs
                    addr @a1, term_state
                    invoke tchrome.prefs_needs_repaint
                    if r0 == 0 then
                        goto .done
                    end
                end

                invoke usys.u_clock_monotonic
                a1 := r0
                addr @a0, rstate
                a0 += RuntimeState.prefs_pool
                invoke rt.pool_can_present
                if r0 == 0 then
                    goto .done
                end

                addr @a0, rstate
                a0 += RuntimeState.prefs_pool
                invoke rt.pool_acquire_back_slot
                if r1 == 0 then
                    goto .done
                end
                slot_i := r0

                addr @t0, rstate
                a1 := r1
                a2:32 = mem32[t0 + RuntimeState.prefs_pool + rt.SurfacePool.native_w]
                a3:32 = mem32[t0 + RuntimeState.prefs_pool + rt.SurfacePool.native_h]
                a4 := a2
                addr_stack @a0, frame.surf
                invoke blit.surface_init

                addr @a0, term_prefs
                addr @a1, term_state
                addr_stack @a2, frame.surf
                addr @a3, render_res
                invoke tchrome.prefs_paint

                addr @a0, rstate
                a3:32 = mem32[a0 + RuntimeState.prefs_cfg_serial]
                a0 += RuntimeState.prefs_pool
                a1 := pch
                a2:32 := slot_i:32
                a4 = 0
                a5 = 0
                invoke rt.pool_present
                if r0 ~= err.OK then
                    addr @t0, term_state
                    movi @t1, core.State.prefs_dirty
                    a0 = 1
                    mem8[t0 + t1] = a0
                end
            .done:
            end
            ret
        end

    // init_assets() — maps optional Slot 4 (fonts.glyf) and Slot 5 (icons.vpk)
    align 4
    init_assets:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
                addr @t0, render_res
                t1 = 0
                mem64[t0 + core.RenderResources.fonts] = t1
                mem64[t0 + core.RenderResources.icons_pack] = t1
                mem64[t0 + core.RenderResources.icons_len] = t1
                addr @t1, vec_scratch
                mem64[t0 + core.RenderResources.scratch] = t1
                movi @t1, VEC_SCRATCH_BYTES
                mem64[t0 + core.RenderResources.scratch_len] = t1

                movi @a0, proto.HANDLE_FONTS
                movi @a1, rt.MAGIC_GLYF
                a2 = 32
                a3 = 1
                invoke rt.map_ro_asset_vmo
                if r0 ~= 0 then
                    addr @t0, rstate
                    mem64[t0 + RuntimeState.fonts_va] = r0
                    mem64[t0 + RuntimeState.fonts_map_len] = r1
                    a2 := r1
                    a1 := r0
                    addr @a0, font_svc
                    addr @a3, font_cache
                    movi @a4, FONT_CACHE_BYTES
                    invoke font.init_trusted
                    if r0 == font.OK then
                        addr @t0, rstate
                        t1 = 1
                        mem32[t0 + RuntimeState.has_fonts] = t1:32
                        addr @t0, render_res
                        addr @t1, font_svc
                        mem64[t0 + core.RenderResources.fonts] = t1
                    end
                end

                movi @a0, proto.HANDLE_ICONS
                movi @a1, rt.MAGIC_VPK2
                a2 = 32
                a3 = 1
                invoke rt.map_ro_asset_vmo
                if r0 ~= 0 then
                    addr @t0, rstate
                    mem64[t0 + RuntimeState.icons_va] = r0
                    mem64[t0 + RuntimeState.icons_map_len] = r1
                    addr @t0, render_res
                    mem64[t0 + core.RenderResources.icons_pack] = r0
                    mem64[t0 + core.RenderResources.icons_len] = r1
                end
            end
            ret
        end

    // load_persisted_configs() — reads /Settings/Terminal/config.toml & /Settings/shell.toml via Slot 8 HANDLE_STORAGE
    align 4
    load_persisted_configs:
        do
            let fsz @ abi.s0, oid @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.has_storage]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, locals(oinfo: u8[sproto.ObjectInfo.SIZE]), align 16
                // 1. /Settings/Terminal/config.toml
                movi @a0, HANDLE_STORAGE
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                addr @a3, str_term_toml_path
                a4 = 29
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.oinfo
                    oid = mem64[t0 + sproto.ObjectInfo.object_id]
                    fsz = mem64[t0 + sproto.ObjectInfo.size_bytes]
                    if fsz ~= 0 then
                        movi @t1, 16383
                        if fsz >u t1 then
                            fsz := t1
                        end
                        movi @a0, HANDLE_STORAGE
                        addr @a1, rstate
                        a1 += RuntimeState.fs_port_h
                        a2 := oid
                        a3 = 0
                        addr @a4, toml_io_buf
                        a5 := fsz
                        invoke storage.read_file_bytes
                        if r1 == err.OK then
                            if r0 ~= 0 then
                                a2 := r0
                                addr @a0, term_state
                                addr @a1, toml_io_buf
                                invoke core.load_terminal_toml
                            end
                        end
                    end
                end

                // 2. /Settings/shell.toml
                movi @a0, HANDLE_STORAGE
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                addr @a3, str_shell_toml_p
                a4 = 19
                addr_stack @a5, frame.oinfo
                invoke storage.open_path
                if r0 == err.OK then
                    addr_stack @t0, frame.oinfo
                    oid = mem64[t0 + sproto.ObjectInfo.object_id]
                    fsz = mem64[t0 + sproto.ObjectInfo.size_bytes]
                    if fsz ~= 0 then
                        movi @t1, 16383
                        if fsz >u t1 then
                            fsz := t1
                        end
                        movi @a0, HANDLE_STORAGE
                        addr @a1, rstate
                        a1 += RuntimeState.fs_port_h
                        a2 := oid
                        a3 = 0
                        addr @a4, toml_io_buf
                        a5 := fsz
                        invoke storage.read_file_bytes
                        if r1 == err.OK then
                            if r0 ~= 0 then
                                a2 := r0
                                addr @a0, term_state
                                addr @a1, toml_io_buf
                                invoke core.load_shell_toml
                            end
                        end
                    end
                end
            end
            ret
        end

    // ensure_settings_dirs() -> ret0 = 1 if /Settings and /Settings/Terminal exist, else 0
    align 4
    ensure_settings_dirs:
        do
            let s_oid @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, locals(dinfo: u8[sproto.ObjectInfo.SIZE]), align 16
                movi @a0, HANDLE_STORAGE
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                addr @a3, str_settings_dir
                a4 = 8
                addr_stack @a5, frame.dinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    movi @a0, HANDLE_STORAGE
                    addr @a1, rstate
                    a1 += RuntimeState.fs_port_h
                    a2 = 0
                    a3 = sproto.OBJECT_KIND_DIRECTORY
                    addr @a4, str_settings_dir
                    a5 = 8
                    invoke storage.create_object
                    if r1 ~= err.OK then
                        movi @t0, err.ERR_EXISTS
                        if r1 ~= t0 then
                            r0 = 0
                            goto .done
                        end
                    end
                    movi @a0, HANDLE_STORAGE
                    addr @a1, rstate
                    a1 += RuntimeState.fs_port_h
                    a2 = 0
                    addr @a3, str_settings_dir
                    a4 = 8
                    addr_stack @a5, frame.dinfo
                    invoke storage.open_path
                    if r0 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                end
                addr_stack @t0, frame.dinfo
                s_oid = mem64[t0 + sproto.ObjectInfo.object_id]

                movi @a0, HANDLE_STORAGE
                addr @a1, rstate
                a1 += RuntimeState.fs_port_h
                a2 = 0
                addr @a3, str_term_dir_path
                a4 = 17
                addr_stack @a5, frame.dinfo
                invoke storage.open_path
                if r0 ~= err.OK then
                    movi @a0, HANDLE_STORAGE
                    addr @a1, rstate
                    a1 += RuntimeState.fs_port_h
                    a2 := s_oid
                    a3 = sproto.OBJECT_KIND_DIRECTORY
                    addr @a4, str_term_dir_name
                    a5 = 8
                    invoke storage.create_object
                    if r1 ~= err.OK then
                        movi @t0, err.ERR_EXISTS
                        if r1 ~= t0 then
                            r0 = 0
                            goto .done
                        end
                    end
                end
                r0 = 1
            .done:
            end
            ret
        end

    // sync_config_saves() — atomically persists pending TOML edits & hot-reloads all live shell panes!
    align 4
    sync_config_saves:
        do
            let sflags @ abi.s0, wlen @ abi.s1, pid @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @a0, term_state
                invoke core.take_pending_save_flags
                sflags:32 := r0:32
                if sflags:32 == 0 then
                    goto .done
                end

                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_storage]
                if t1:32 == 0 then
                    goto .done
                end

                invoke ensure_settings_dirs
                if r0 == 0 then
                    goto .done
                end

                // Bit 0: save /Settings/Terminal/config.toml
                t0 := sflags
                t0 &= 1
                if t0 ~= 0 then
                    addr @a0, term_state
                    addr @a1, toml_io_buf
                    movi @a2, 16384
                    invoke core.format_terminal_toml
                    wlen := r0
                    if wlen ~= 0 then
                        movi @a0, HANDLE_STORAGE
                        addr @a1, rstate
                        a1 += RuntimeState.fs_port_h
                        addr @a2, str_term_toml_path
                        a3 = 29
                        addr @a4, toml_io_buf
                        a5 := wlen
                        invoke storage.write_path_atomic
                    end
                end

                // Bit 1: save /Settings/shell.toml + broadcast CON_OP_RELOAD_CFG to every live shell pane!
                t0 := sflags
                t0 &= 2
                if t0 ~= 0 then
                    addr @a0, term_state
                    addr @a1, toml_io_buf
                    movi @a2, 16384
                    invoke core.format_shell_toml
                    wlen := r0
                    if wlen ~= 0 then
                        movi @a0, HANDLE_STORAGE
                        addr @a1, rstate
                        a1 += RuntimeState.fs_port_h
                        addr @a2, str_shell_toml_p
                        a3 = 19
                        addr @a4, toml_io_buf
                        a5 := wlen
                        invoke storage.write_path_atomic

                        pid = 0
                        while pid <u core.MAX_PANES do
                            addr @t0, pane_ctl
                            t1 = mem64[t0 + pid * 8]
                            if t1 ~= 0 then
                                a0 := pid
                                a1 = pcon.CON_OP_RELOAD_CFG
                                a2 = 0
                                a3 = 0
                                invoke send_pane_ctrl
                            end
                            pid += 1
                        end
                    end
                end
            .done:
            end
            ret
        end

    // request_new_window() — sends fire-and-forget "new_window" on Slot 9 HANDLE_SHELL_BROKER
    align 4
    request_new_window:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.has_broker]
            if t1:32 == 0 then
                ret
            end
            frame save abi.lr, align 16
                addr @t0, chan_desc
                addr @t1, str_new_window
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]   = t1
                t1 = 10
                mem32[t0 + ipc.ChanMsgDesc.bytes_len]   = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags]       = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad]         = t1:32

                a0 = sc.SYS_CHAN_SEND
                movi @a1, HANDLE_SHELL_BROKER
                addr @a2, chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // send_pane_ctrl(pid, kind, a16, b16) — sends 16-byte ConCtrlFrame on pane_ctl[pid]
    align 4
    send_pane_ctrl:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u core.MAX_PANES then
                ret
            end
            frame save abi.lr, align 16
                addr @t0, pane_ctl
                t1 = mem64[t0 + a0 * 8]
                if t1 ~= 0 then
                    addr @t0, ctl_frame
                    mem32[t0 + pcon.ConCtrlFrame.kind] = a1:32
                    mem16[t0 + pcon.ConCtrlFrame.a16]  = a2
                    mem16[t0 + pcon.ConCtrlFrame.b16]  = a3
                    a0 = 0
                    mem32[t0 + pcon.ConCtrlFrame.c32]  = a0:32
                    mem32[t0 + pcon.ConCtrlFrame.d32]  = a0:32

                    addr @a2, chan_desc
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr]   = t0
                    t0 = pcon.ConCtrlFrame.SIZE
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len]   = t0:32
                    mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = a0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = a0:32
                    mem32[a2 + ipc.ChanMsgDesc.flags]       = a0:32
                    mem32[a2 + ipc.ChanMsgDesc.pad]         = a0:32

                    a0 = sc.SYS_CHAN_SEND
                    a1 := t1
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // teardown_pane(pid) — sends HANGUP, unbinds/closes IO & CTL handles, unmaps & frees pane VmObj
    align 4
    teardown_pane:
        do
            let pid @ abi.s0, hio @ abi.s1, hctl @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u core.MAX_PANES then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pid := a0

                addr @t0, pane_ctl
                hctl = mem64[t0 + pid * 8]
                if hctl ~= 0 then
                    a0 := pid
                    a1 = pcon.CON_OP_HANGUP
                    a2 = 0
                    a3 = 0
                    invoke send_pane_ctrl
                    addr @t0, pane_ctl
                    t1 = 0
                    mem64[t0 + pid * 8] = t1
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := hctl
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                addr @t0, pane_io
                hio = mem64[t0 + pid * 8]
                if hio ~= 0 then
                    t1 = 0
                    mem64[t0 + pid * 8] = t1
                    addr @t0, rstate
                    a1 = mem64[t0 + RuntimeState.port_h]
                    if a1 ~= 0 then
                        a0 = sc.SYS_PORT_BIND
                        a2 := hio
                        a3 = 0
                        a4 := pid
                        a4 += KEY_PANE_IO_BASE
                        a5 = ipc.PORT_BIND_UNBIND
                        invoke usys.u_syscall5
                    end
                    movi @t0, HANDLE_SHELL_IO
                    if hio ~= t0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := hio
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end

                addr @t0, pane_vmo
                a0 = mem64[t0 + pid * 8]
                addr @t1, pane_va
                a1 = mem64[t1 + pid * 8]
                a2 = 0
                mem64[t0 + pid * 8] = a2
                mem64[t1 + pid * 8] = a2
                if a0 ~= 0 then
                    movi @a2, core.PANE_VMO_BYTES
                    invoke rt.free_vmo
                end

                addr @t0, pane_last_dims
                t1 = 0
                mem32[t0 + pid * 4] = t1:32
            end
            ret
        end

    // spawn_pane_shell(pid) — allocates on-demand 1.6 MiB VmObj + spawns real isolated shell.exe via broker!
    align 4
    spawn_pane_shell:
        do
            let pid @ abi.s0, term_io @ abi.s1, sh_io @ abi.s2, term_ctl @ abi.s3, sh_ctl @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u core.MAX_PANES then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[ipc.PortEvent.SIZE], rep: u8[16], rxh: u64, deadline: u64), align 16
                pid := a0
                term_io = 0
                sh_io = 0
                term_ctl = 0
                sh_ctl = 0

                // 1. Allocate & map on-demand VmObj for pane cells + alt_cells + 512-line scrollback
                addr @t0, pane_va
                t1 = mem64[t0 + pid * 8]
                if t1 == 0 then
                    a0 = sc.SYS_VMOBJ_CREATE
                    movi @a1, proto.HANDLE_SELF_JOB
                    movi @a2, core.PANE_VMO_BYTES
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .done
                    end
                    term_io := r0                   // temporarily hold vmo_h
                    movi @a0, proto.HANDLE_SELF_SPACE
                    a1 = 0
                    a2 := term_io
                    a3 = 0
                    movi @a4, core.PANE_VMO_BYTES
                    a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := term_io
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        goto .done
                    end
                    addr @t0, pane_vmo
                    mem64[t0 + pid * 8] = term_io
                    addr @t0, pane_va
                    mem64[t0 + pid * 8] = r0
                    term_io = 0

                    // Bind buffers into PaneState
                    a2 := r0
                    a3 := r0
                    movi @t0, PANE_ALT_OFF
                    a3 += t0
                    a4 := r0
                    movi @t0, PANE_SB_OFF
                    a4 += t0
                    addr @a0, term_state
                    a1 := pid
                    invoke core.bind_pane_buffers
                end

                // 2. Spawn real shell.exe via HANDLE_SHELL_BROKER (Slot 9) if available!
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_broker]
                if t1:32 ~= 0 then
                    // Create full-duplex 64 KiB ByteStream pair (term_io, sh_io)
                    a0 = sc.SYS_STREAM_CREATE
                    movi @a1, proto.HANDLE_SELF_JOB
                    movi @a2, 65536
                    a3 = 0
                    addr @a4, pair_ends
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .offline
                    end
                    addr @t0, pair_ends
                    term_io = mem64[t0 + 0]
                    sh_io = mem64[t0 + 8]

                    // Create ChannelEnd pair (term_ctl, sh_ctl) for CON_OP_RESIZE / CON_OP_HANGUP
                    a0 = sc.SYS_CHAN_CREATE
                    movi @a1, proto.HANDLE_SELF_JOB
                    a2 = 8
                    a3 = 0
                    addr @a4, pair_ends
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .broker_fail
                    end
                    addr @t0, pair_ends
                    term_ctl = mem64[t0 + 0]
                    sh_ctl = mem64[t0 + 8]

                    // Send "spawn_shell" + GRANT_MOVE [sh_io, sh_ctl] on HANDLE_SHELL_BROKER
                    addr @t0, broker_grants
                    mem64[t0 + sys.HandleGrant.src_handle] = sh_io
                    t1 = 0
                    mem32[t0 + sys.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + sys.HandleGrant.rights_mask] = t1:32
                    t1 = sys.GRANT_MOVE
                    mem32[t0 + sys.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + sys.HandleGrant.pad] = t1:32

                    t0 += sys.HandleGrant.SIZE
                    mem64[t0 + sys.HandleGrant.src_handle] = sh_ctl
                    t1 = 0
                    mem32[t0 + sys.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + sys.HandleGrant.rights_mask] = t1:32
                    t1 = sys.GRANT_MOVE
                    mem32[t0 + sys.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + sys.HandleGrant.pad] = t1:32

                    addr @t0, chan_desc
                    addr @t1, str_spawn_shell
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                    t1 = 11
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    addr @t1, broker_grants
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    t1 = 2
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    t1 = 0
                    mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                    a0 = sc.SYS_CHAN_SEND
                    movi @a1, HANDLE_SHELL_BROKER
                    addr @a2, chan_desc
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .broker_fail
                    end
                    sh_io = 0
                    sh_ctl = 0

                    // Wait up to 2s on private broker_port_h for "ok" reply
                    invoke usys.u_clock_monotonic
                    movi @t1, 2000000000
                    r0 += t1
                    mem64[stack + frame.deadline] = r0

                .wait_rep:
                    a0 = sc.SYS_PORT_WAIT
                    addr @t0, rstate
                    a1 = mem64[t0 + RuntimeState.broker_port_h]
                    addr_stack @a2, frame.ev
                    a3 = 1
                    a4 = mem64[stack + frame.deadline]
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .broker_fail
                    end
                    if r0 == 0 then
                        goto .broker_fail
                    end

                    t0 = 0
                    mem64[stack + frame.rxh] = t0
                    movi @a0, HANDLE_SHELL_BROKER
                    addr_stack @a1, frame.rep
                    a2 = 16
                    addr_stack @a3, frame.rxh
                    invoke window.receive_event
                    t0 = err.ERR_AGAIN
                    if r1 == t0 then
                        goto .wait_rep
                    end
                    sh_io := r0
                    sh_ctl := r1
                    a0 = mem64[stack + frame.rxh]
                    if a0 ~= 0 then
                        a1 = 0
                        a2 = 0
                        invoke rt.free_vmo
                    end
                    if sh_ctl ~= err.OK then
                        sh_io = 0
                        sh_ctl = 0
                        goto .broker_fail
                    end
                    if sh_io <u 2 then
                        sh_io = 0
                        sh_ctl = 0
                        goto .broker_fail
                    end
                    sh_io = 0
                    sh_ctl = 0
                    addr_stack @t0, frame.rep
                    t1 = mem8[t0 + 0]
                    if t1 ~= 'o' then
                        goto .broker_fail
                    end
                    t1 = mem8[t0 + 1]
                    if t1 ~= 'k' then
                        goto .broker_fail
                    end

                    // Success! Record handles & bind term_io to master port_h
                    addr @t0, pane_io
                    mem64[t0 + pid * 8] = term_io
                    addr @t0, pane_ctl
                    mem64[t0 + pid * 8] = term_ctl

                    addr @t0, rstate
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a0 = sc.SYS_PORT_BIND
                    a2 := term_io
                    a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    a4 := pid
                    a4 += KEY_PANE_IO_BASE
                    a5 = 0
                    invoke usys.u_syscall5

                    addr @t0, pane_last_dims
                    t1 = 0
                    mem32[t0 + pid * 4] = t1:32
                    goto .done
                end

                // 3. Legacy fallback (only when launched standalone with Slot 7 ByteStream and no Slot 9 broker)
                if pid == 0 then
                    addr @t0, rstate
                    t1:32 = mem32[t0 + RuntimeState.has_legacy_shell]
                    if t1:32 ~= 0 then
                        movi @t1, HANDLE_SHELL_IO
                        addr @t0, pane_io
                        mem64[t0 + 0] = t1
                        addr @t0, rstate
                        a1 = mem64[t0 + RuntimeState.port_h]
                        a0 = sc.SYS_PORT_BIND
                        a2 := t1
                        a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                        a4 = KEY_PANE_IO_BASE
                        a5 = 0
                        invoke usys.u_syscall5
                        goto .done
                    end
                end
                goto .offline

            .broker_fail:
                if term_io ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := term_io
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if sh_io ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := sh_io
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if term_ctl ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := term_ctl
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                if sh_ctl ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := sh_ctl
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .offline:
                addr @a0, term_state
                a1 := pid
                invoke core.write_offline_banner
            .done:
            end
            ret
        end

    // sync_pane_resizes() — sends CON_OP_RESIZE(cols, rows) to every live pane whose dimensions changed
    align 4
    sync_pane_resizes:
        do
            let pid @ abi.s0, dims @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                pid = 0
                while pid <u core.MAX_PANES do
                    addr @t0, pane_ctl
                    t1 = mem64[t0 + pid * 8]
                    if t1 ~= 0 then
                        addr @a0, term_state
                        a1 := pid
                        invoke core.get_pane_dims
                        dims:32 := r0:32
                        if dims:32 ~= 0 then
                            addr @t0, pane_last_dims
                            t1:32 = mem32[t0 + pid * 4]
                            if t1:32 ~= dims:32 then
                                mem32[t0 + pid * 4] = dims:32
                                a0 := pid
                                a1 = pcon.CON_OP_RESIZE
                                a2 := dims
                                a2 >>= 16
                                a2 &= 0xFFFF
                                a3 := dims
                                a3 &= 0xFFFF
                                invoke send_pane_ctrl
                            end
                        end
                    end
                    pid += 1
                end
            end
            ret
        end

    // sync_pane_lifecycle() — drains pending pane closes, spawns pending new panes, syncs resizes!
    align 4
    sync_pane_lifecycle:
        do
            let mask @ abi.s0, pid @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @a0, term_state
                invoke core.take_pending_close_mask
                mask:32 := r0:32
                pid = 0
                while mask ~= 0 do
                    t0 := mask
                    t0 &= 1
                    if t0 ~= 0 then
                        a0 := pid
                        invoke teardown_pane
                    end
                    mask >>= 1
                    pid += 1
                end

                addr @a0, term_state
                invoke core.take_pending_spawn_mask
                mask:32 := r0:32
                pid = 0
                while mask ~= 0 do
                    t0 := mask
                    t0 &= 1
                    if t0 ~= 0 then
                        a0 := pid
                        invoke spawn_pane_shell
                    end
                    mask >>= 1
                    pid += 1
                end

                invoke sync_pane_resizes
            end
            ret
        end

    // flush_frame() — repaints dirty terminal rows/panes/chrome into inactive back slot & submits DamageRects
    align 4
    flush_frame:
        do
            let slot_i @ abi.s0, dmg_cnt @ abi.s1, now_ns @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rstate
            t1 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_va]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(surf: u8[blit.BlitSurface.SIZE]), align 16
                // Sync dynamic OSC title if changed
                addr @t0, term_state
                movi @t1, core.State.title_changed
                t0 += t1
                t1:32 = mem32[t0]
                if t1:32 ~= 0 then
                    a0 = 0
                    mem32[t0] = a0:32
                    addr @t0, term_state
                    movi @t1, core.State.title_len
                    t0 += t1
                    a2:32 = mem32[t0]
                    addr @a1, term_state
                    movi @t1, core.State.title
                    a1 += t1
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.set_title
                end

                // Sync Milotic UIML chrome (HeaderBar, TabBar, SearchBar) & viewport geometry
                addr @a0, term_chrome
                addr @a1, term_state
                addr @t0, render_res
                a2 = mem64[t0 + core.RenderResources.fonts]
                invoke tchrome.sync

                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.fresh_pool]
                if t1:32 ~= 0 then
                    addr @t0, term_state
                    movi @t1, core.State.dirty_full
                    t0 += t1
                    a0 = 1
                    mem32[t0] = a0:32
                else
                    addr @a0, term_chrome
                    invoke tchrome.needs_chrome_repaint
                    if r0 == 0 then
                        addr @a0, term_state
                        invoke core.has_dirty
                        if r0 == 0 then
                            goto .done
                        end
                    end
                end

                invoke usys.u_clock_monotonic
                now_ns := r0
                addr @a0, rstate
                a1 := now_ns
                invoke rt.pool_can_present
                if r0 == 0 then
                    goto .done
                end

                addr @a0, term_chrome
                invoke tchrome.needs_chrome_repaint
                dmg_cnt := r0
                addr @a0, term_state
                invoke core.needs_full_repaint
                dmg_cnt |= r0
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.fresh_pool]
                dmg_cnt |= t1
                addr @a0, rstate
                if dmg_cnt ~= 0 then
                    invoke rt.pool_acquire_back_slot
                else
                    invoke rt.pool_sync_back_slot
                end
                if r1 == 0 then
                    goto .done
                end
                slot_i := r0

                addr @t0, rstate
                a1 := r1
                a2:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.native_w]
                a3:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.native_h]
                a4 := a2
                addr_stack @a0, frame.surf
                invoke blit.surface_init

                if dmg_cnt ~= 0 then
                    // Full Milotic chrome + native VT500 viewport + Milotic overlays pass
                    addr @a0, term_chrome
                    addr_stack @a1, frame.surf
                    addr @a2, render_res
                    invoke tchrome.paint_chrome

                    addr @a0, term_state
                    addr_stack @a1, frame.surf
                    addr @a2, render_res
                    invoke core.render_viewport_full

                    addr @a0, term_chrome
                    addr_stack @a1, frame.surf
                    addr @a2, render_res
                    invoke tchrome.paint_overlays
                    dmg_cnt = 0
                else
                    // Pure VT500 incremental 1-row damage fast path (0 Milotic overhead)
                    addr @a0, term_state
                    addr_stack @a1, frame.surf
                    addr @a2, render_res
                    addr @a3, damage_rects
                    invoke core.render_frame
                    r0 = sext32(r0)
                    if r0 <s 0 then
                        goto .done
                    end
                    dmg_cnt := r0
                end

                addr @a0, rstate
                a3:32 = mem32[a0 + RuntimeState.config_serial]
                movi @a1, proto.HANDLE_WINDOW
                a2:32 := slot_i:32
                if dmg_cnt == 0 then
                    a4 = 0
                    a5 = 0
                else
                    addr @a4, damage_rects
                    a5:32 := dmg_cnt:32
                end
                invoke rt.pool_present
                if r0 ~= err.OK then
                    addr @t0, term_state
                    movi @t1, core.State.dirty_full
                    t0 += t1
                    a0 = 1
                    mem32[t0] = a0:32
                end
            .done:
            end
            ret
        end

    // write_pane_raw(pid, ptr, len) — writes bytes directly to pane_io[pid]
    align 4
    write_pane_raw:
        do
            let hio @ abi.s0, src @ abi.s1, slen @ abi.s2, sent @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            if a0 >=u core.MAX_PANES then
                ret
            end
            if a2 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, pane_io
                hio = mem64[t0 + a0 * 8]
                if hio == 0 then
                    goto .done
                end
                src := a1
                slen := a2
                sent = 0
                while sent <u slen do
                    a0 = sc.SYS_STREAM_WRITE
                    a1 := hio
                    a2 := src
                    a2 += sent
                    a3 := slen
                    a3 -= sent
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        break
                    end
                    if r0 == 0 then
                        break
                    end
                    sent += r0
                end
            .done:
            end
            ret
        end

    // write_active_shell(ptr, len) — writes bytes to the currently focused inner pane's real shell.exe!
    align 4
    write_active_shell:
        do
            let src @ abi.s0, slen @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0

            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                src := a0
                slen := a1
                addr @a0, term_state
                invoke core.active_pane_id
                a0 := r0
                a1 := src
                a2 := slen
                invoke write_pane_raw
            end
            ret
        end

    // sync_cursor() — reports cursor shape changes to Porygon
    align 4
    sync_cursor:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0
            frame save abi.lr, align 16
                addr @a0, term_state
                invoke core.desired_cursor
                a2 := r0
                addr @a0, rstate
                movi @a1, proto.HANDLE_WINDOW
                invoke rt.sync_cursor
            end
            ret
        end

    // cancel_timer(timer_key)
    align 4
    cancel_timer:
        do
            let tkey @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0

            frame save abi.lr, abi.s0, align 16
                tkey:32 := a0:32
                addr @t0, rstate
                a0 = 0
                if tkey:32 == KEY_ZOOM_TIMER then
                    a0 := t0
                    a0 += RuntimeState.zoom_timer
                elseif tkey:32 == KEY_ALT_BADGE_TIMER then
                    a0 := t0
                    a0 += RuntimeState.alt_timer
                end
                if a0 ~= 0 then
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a2 := tkey
                    a3 = 0
                    a4 = 0
                    invoke rt.anim_timer_sync
                end
            end
            ret
        end

    // arm_timer(timer_key, delay_ms)
    align 4
    arm_timer:
        do
            let tkey @ abi.s0, dms @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                tkey:32 := a0:32
                dms:32 := a1:32

                a0 := tkey
                invoke cancel_timer

                invoke usys.u_clock_monotonic
                a3 := r0
                movi @t0, NS_PER_MS
                a4 := dms
                a4 *= t0

                addr @t0, rstate
                a0 = 0
                if tkey:32 == KEY_ZOOM_TIMER then
                    a0 := t0
                    a0 += RuntimeState.zoom_timer
                elseif tkey:32 == KEY_ALT_BADGE_TIMER then
                    a0 := t0
                    a0 += RuntimeState.alt_timer
                end
                if a0 ~= 0 then
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a2 := tkey
                    invoke rt.anim_timer_sync
                end
            end
            ret
        end

    // ensure_anim_timer()
    align 4
    ensure_anim_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, align 16
                addr @a0, term_state
                invoke core.is_animating
                if r0 == 0 then
                    addr @a0, term_chrome
                    addr @a1, term_prefs
                    invoke tchrome.chrome_has_active_anim
                end
                if r0 == 0 then
                    addr @t0, rstate
                    a0 := t0
                    a0 += RuntimeState.anim_timer
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a2 = KEY_ANIM_TIMER
                    a3 = 0
                    a4 = 0
                    invoke rt.anim_timer_sync
                    goto .done
                end

                invoke usys.u_clock_monotonic
                a3 := r0
                addr @t0, rstate
                a0 := t0
                a0 += RuntimeState.anim_timer
                a1 = mem64[t0 + RuntimeState.port_h]
                a2 = KEY_ANIM_TIMER
                movi @a4, ANIM_FRAME_NS
                invoke rt.anim_timer_sync
            .done:
            end
            ret
        end

    // commit_staged_paste()
    align 4
    commit_staged_paste:
        do
            let plen @ abi.s0, use_bp @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @a0, term_state
                addr @a1, clip_buf
                movi @a2, 1024
                invoke core.take_pending_paste
                plen := r0
                if plen ~= 0 then
                    addr @a0, term_state
                    invoke core.active_tab_bracketed_paste
                    use_bp := r0
                    if use_bp ~= 0 then
                        addr @a0, str_bp_start
                        a1 = 6
                        invoke write_active_shell
                    end
                    addr @a0, clip_buf
                    a1 := plen
                    invoke write_active_shell
                    if use_bp ~= 0 then
                        addr @a0, str_bp_end
                        a1 = 6
                        invoke write_active_shell
                    end
                end
            end
            ret
        end

    // dispatch_outcome(action, aux, press_serial)
    align 4
    dispatch_outcome:
        do
            let act @ abi.s0, aux_v @ abi.s1, pser @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                act:32 := a0:32
                aux_v:32 := a1:32
                pser:32 := a2:32

                if act:32 == core.ACTION_CLOSE then
                    invoke close_prefs_window
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, rstate
                    t1 = 1
                    mem32[t0 + RuntimeState.should_exit] = t1:32
                elseif act:32 == core.ACTION_TOGGLE_MAX then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 = proto.REQUEST_TOGGLE_MAX
                    invoke window.request_state
                elseif act:32 == core.ACTION_MINIMIZE then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 = proto.REQUEST_MINIMIZE
                    invoke window.request_state
                elseif act:32 == core.ACTION_BEGIN_MOVE then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := pser
                    invoke window.begin_move
                elseif act:32 == core.ACTION_BEGIN_RESIZE then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := pser
                    a2 := aux_v
                    invoke window.begin_resize
                elseif act:32 == core.ACTION_CLIPBOARD_COPY then
                    addr @a0, term_state
                    addr @a1, clip_buf
                    movi @a2, 1024
                    invoke core.copy_selection
                    if r0 ~= 0 then
                        a2 := r0
                        movi @a0, proto.HANDLE_WINDOW
                        addr @a1, clip_buf
                        invoke window.clipboard_set
                    end
                elseif act:32 == core.ACTION_CLIPBOARD_PASTE then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.clipboard_get
                elseif act:32 == core.ACTION_RECONFIG_METRICS then
                    addr @a0, term_state
                    addr @t0, render_res
                    a1 = mem64[t0 + core.RenderResources.fonts]
                    invoke core.recalc_metrics
                elseif act:32 == core.ACTION_SEND_KEY then
                    if aux_v ~= 0 then
                        addr @a0, key_tx_buf
                        a1 := aux_v
                        invoke write_active_shell
                    end
                elseif act:32 == core.ACTION_ARM_TIMER then
                    a0 := aux_v
                    a0 >>= 16
                    a1 := aux_v
                    a1 &= 0xFFFF
                    invoke arm_timer
                elseif act:32 == core.ACTION_CANCEL_TIMER then
                    a0 := aux_v
                    invoke cancel_timer
                elseif act:32 == core.ACTION_COMMIT_PASTE then
                    invoke commit_staged_paste
                elseif act:32 == core.ACTION_COPY_LAST_OUTPUT then
                    addr @a0, term_state
                    addr @a1, clip_buf
                    movi @a2, 1024
                    invoke core.copy_last_output
                    if r0 ~= 0 then
                        a2 := r0
                        movi @a0, proto.HANDLE_WINDOW
                        addr @a1, clip_buf
                        invoke window.clipboard_set
                    end
                elseif act:32 == core.ACTION_RECONFIG_ZOOM then
                    addr @a0, term_state
                    addr @t0, render_res
                    a1 = mem64[t0 + core.RenderResources.fonts]
                    invoke core.recalc_metrics
                    a0 = KEY_ZOOM_TIMER
                    a1 = 1500
                    invoke arm_timer
                elseif act:32 == core.ACTION_NEW_WINDOW then
                    invoke request_new_window
                elseif act:32 == core.ACTION_OPEN_PREFS then
                    invoke open_prefs_window
                elseif act:32 == core.ACTION_CLOSE_PREFS then
                    invoke close_prefs_window
                end

                invoke sync_config_saves
                invoke sync_pane_lifecycle
            end
            ret
        end

    // drain_pane_stream(pid) — reads all available bytes from pane_io[pid]; closes pane/tab/window on shell exit!
    align 4
    drain_pane_stream:
        do
            let pid @ abi.s0, hio @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u core.MAX_PANES then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                pid := a0
                addr @t0, pane_io
                hio = mem64[t0 + pid * 8]
                if hio == 0 then
                    goto .finish
                end
            .read_more:
                a0 = sc.SYS_STREAM_READ
                a1 := hio
                addr @a2, shell_rx_buf
                movi @a3, 2048
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .finish
                end
                if r1 ~= err.OK then
                    goto .peer_gone
                end
                if r0 == 0 then
                .peer_gone:
                    // Shell exited cleanly or crashed -> close this pane (closes tab/window if last!)
                    addr @a0, term_state
                    a1 := pid
                    invoke core.on_pane_exited
                    if r0:32 == core.ACTION_CLOSE then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, rstate
                        t1 = 1
                        mem32[t0 + RuntimeState.should_exit] = t1:32
                    end
                    invoke sync_pane_lifecycle
                    goto .finish
                end
                a3 := r0
                addr @a0, term_state
                a1 := pid
                addr @a2, shell_rx_buf
                invoke core.feed_bytes_to_pane

                // Flush any VT response generated by DSR (e.g. CSI 6n -> ESC[row;colR)
                addr @a0, term_state
                addr @a1, key_tx_buf
                a2 = 64
                invoke core.take_reply
                if r0 ~= 0 then
                    a2 := r0
                    a0 := pid
                    addr @a1, key_tx_buf
                    invoke write_pane_raw
                end
                goto .read_more

            .finish:
            end
            ret
        end

    // send_launch_cd() — reads optional HANDLE_LAUNCH_ARGS (Slot 10) and writes sanitized "cd <arg>\n" to Pane 0
    align 4
    send_launch_cd:
        do
            let alen @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(arg_buf: u8[256], cmd_buf: u8[264]), align 16
                addr_stack @a0, frame.arg_buf
                a1 = 255
                invoke rt.read_launch_arg
                if r0 == 0 then
                    goto .done
                end
                alen := r0

                addr_stack @a0, frame.arg_buf
                idx = 0
                while idx <u alen do
                    t0 = mem8[a0 + idx]
                    if t0 <u 0x20 then
                        goto .done
                    end
                    if t0 == 0x7F then
                        goto .done
                    end
                    idx += 1
                end

                addr_stack @a1, frame.cmd_buf
                t0 = 'c'
                mem8[a1 + 0] = t0
                t0 = 'd'
                mem8[a1 + 1] = t0
                t0 = ' '
                mem8[a1 + 2] = t0
                idx = 0
                while idx <u alen do
                    t0 = mem8[a0 + idx]
                    t1 := idx
                    t1 += 3
                    mem8[a1 + t1] = t0
                    idx += 1
                end
                t1 := alen
                t1 += 3
                t0 = 0x0A
                mem8[a1 + t1] = t0

                a0 = 0
                a2 := alen
                a2 += 4
                invoke write_pane_raw
            .done:
            end
            ret
        end

    // handle_drop_payload(ptr, len) — strips control chars (< 0x20, 0x7F) and pastes into active pane shell
    align 4
    handle_drop_payload:
        do
            let src @ abi.s0, slen @ abi.s1, wlen @ abi.s2, idx @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1
            let t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(clean_buf: u8[256]), align 16
                src := a0
                slen := a1
                if slen >u 255 then
                    slen = 255
                end
                addr_stack @a0, frame.clean_buf
                wlen = 0
                idx = 0
                while idx <u slen do
                    t0 = mem8[src + idx]
                    if t0 >=u 0x20 then
                        if t0 ~= 0x7F then
                            mem8[a0 + wlen] = t0
                            wlen += 1
                        end
                    end
                    idx += 1
                end
                if wlen ~= 0 then
                    a1 := wlen
                    invoke write_active_shell
                end
            end
            ret
        end

    // handle_window_event(buf_ptr, blen, rx_handle)
    align 4
    handle_window_event:
        do
            let bufp @ abi.s0, blen @ abi.s1, kind @ abi.s2, rxh @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(pout: u8[core.PointerOutcome.SIZE], new_va: u64, new_mlen: u64), align 16
                bufp := a0
                blen := a1
                rxh := a2
                if blen <u proto.Header.SIZE then
                    goto .done
                end
                kind = mem16[bufp + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen <u proto.ConfigureEvent.SIZE then
                        goto .done
                    end
                    addr @t0, rstate
                    t1:32 = mem32[bufp + proto.Header.serial]
                    mem32[t0 + RuntimeState.config_serial] = t1:32

                    movi @a0, proto.HANDLE_WINDOW
                    a1:32 = mem32[bufp + proto.Header.serial]
                    invoke window.ack_configure

                    invoke usys.u_clock_monotonic
                    a3 := r0
                    addr @a0, term_state
                    a1 := bufp
                    addr @t0, render_res
                    a2 = mem64[t0 + core.RenderResources.fonts]
                    invoke core.configure

                    addr @a0, rstate
                    movi @a1, proto.HANDLE_WINDOW
                    a2:32 = mem32[bufp + proto.ConfigureEvent.native_width]
                    a3:32 = mem32[bufp + proto.ConfigureEvent.native_height]
                    a4 = 64
                    a5 = 64
                    invoke rt.ensure_pool_size

                    invoke sync_pane_lifecycle

                elseif kind == proto.EVENT_FRAME_SHOWN then
                    addr @a0, rstate
                    a1:32 = mem32[bufp + proto.Header.serial]
                    invoke rt.pool_on_frame_shown_serial

                elseif kind == proto.EVENT_BUFFER_RELEASED then
                    addr @a0, rstate
                    invoke rt.retire_old_pool

                elseif kind == proto.EVENT_FOCUS then
                    a1:32 = mem32[bufp + proto.Header.aux]
                    kind := a1
                    addr @a0, term_state
                    invoke core.set_focus
                    if kind == 0 then
                        a0 = KEY_ALT_BADGE_TIMER
                        invoke cancel_timer
                    end

                elseif kind == proto.EVENT_POINTER then
                    if blen <u proto.PointerEvent.SIZE then
                        goto .done
                    end
                    invoke usys.u_clock_monotonic
                    a3 := r0
                    addr @a0, term_chrome
                    addr @a1, term_state
                    a2 := bufp
                    addr @t0, render_res
                    a4 = mem64[t0 + core.RenderResources.fonts]
                    addr_stack @a5, frame.pout
                    invoke tchrome.on_pointer
                    if r0 == 0 then
                        invoke usys.u_clock_monotonic
                        a2 := r0
                        addr @a0, term_state
                        a1 := bufp
                        addr_stack @a3, frame.pout
                        invoke core.on_pointer
                    end

                    addr_stack @t0, frame.pout
                    a0:32 = mem32[t0 + core.PointerOutcome.action]
                    a1:32 = mem32[t0 + core.PointerOutcome.aux]
                    a2:32 = mem32[bufp + proto.PointerEvent.press_serial]
                    invoke dispatch_outcome

                elseif kind == proto.EVENT_KEY then
                    if blen <u proto.KeyEvent.SIZE then
                        goto .done
                    end
                    addr @a0, term_chrome
                    addr @a1, term_state
                    a2 := bufp
                    addr @t0, render_res
                    a3 = mem64[t0 + core.RenderResources.fonts]
                    addr_stack @a4, frame.pout
                    invoke tchrome.on_key
                    if r0 == 0 then
                        addr @a0, term_state
                        a1 := bufp
                        addr @a2, key_tx_buf
                        addr_stack @a3, frame.pout
                        invoke core.on_key
                    end

                    addr_stack @t0, frame.pout
                    a0:32 = mem32[t0 + core.PointerOutcome.action]
                    a1:32 = mem32[t0 + core.PointerOutcome.aux]
                    a2 = 0
                    invoke dispatch_outcome

                elseif kind == proto.EVENT_CLIPBOARD_DATA then
                    if blen >u proto.Header.SIZE then
                        t0 := blen
                        t0 -= proto.Header.SIZE
                        t1:32 = mem32[bufp + proto.Header.aux]
                        if t1 <u t0 then
                            t0 := t1
                        end
                        if t0 ~= 0 then
                            a2 := t0
                            a1 := bufp
                            a1 += proto.Header.SIZE
                            addr @a0, term_state
                            invoke core.stage_paste
                            if r0:32 == core.ACTION_COMMIT_PASTE then
                                invoke commit_staged_paste
                            end
                        end
                    end

                elseif kind == proto.EVENT_DROP then
                    if blen >=u proto.DropEvent.SIZE then
                        t0:32 = mem32[bufp + proto.DropEvent.kind]
                        if t0:32 == 2 then
                            t1:32 = mem32[bufp + proto.DropEvent.payload_len]
                            if t1:32 ~= 0 then
                                if t1:32 <=u 255 then
                                    t0 := blen
                                    t0 -= proto.DropEvent.SIZE
                                    if t1 <=u t0 then
                                        a0 := bufp
                                        a0 += proto.DropEvent.SIZE
                                        a1 := t1
                                        invoke handle_drop_payload
                                    end
                                end
                            end
                        elseif t0:32 == 3 then
                            t1:32 = mem32[bufp + proto.DropEvent.payload_len]
                            if t1:32 ~= 0 then
                                if t1:32 <=u 255 then
                                    t0 := blen
                                    t0 -= proto.DropEvent.SIZE
                                    if t1 <=u t0 then
                                        a0 := bufp
                                        a0 += proto.DropEvent.SIZE
                                        a1 := t1
                                        invoke handle_drop_payload
                                    end
                                end
                            end
                        end
                    end

                elseif kind == proto.EVENT_FONT_CHANGED then
                    if rxh ~= 0 then
                        a0 := rxh
                        movi @a1, rt.MAGIC_GLYF
                        a2 = 48
                        a3 = 1
                        addr_stack @a4, frame.new_va
                        addr_stack @a5, frame.new_mlen
                        invoke rt.map_ro_vmo_ex
                        if r0 ~= 0 then
                            a2 := r1
                            a1 := r0
                            addr @a0, font_svc
                            addr @a3, font_cache
                            movi @a4, FONT_CACHE_BYTES
                            invoke font.init
                            if r0 == font.OK then
                                addr @t0, rstate
                                t1 = 1
                                mem32[t0 + RuntimeState.has_fonts] = t1:32
                                addr @t0, render_res
                                addr @t1, font_svc
                                mem64[t0 + core.RenderResources.fonts] = t1

                                addr @t0, rstate
                                a1 = mem64[t0 + RuntimeState.fonts_va]
                                a2 = mem64[t0 + RuntimeState.fonts_map_len]
                                if a1 ~= 0 then
                                    if a2 ~= 0 then
                                        addr @a0, font_svc
                                        invoke font.set_fallback
                                    end
                                end

                                addr @t0, rstate
                                a0 = mem64[t0 + RuntimeState.custom_font_vmo]
                                a1 = mem64[t0 + RuntimeState.custom_font_va]
                                a2 = mem64[t0 + RuntimeState.custom_font_mlen]
                                invoke rt.free_vmo

                                addr @t0, rstate
                                mem64[t0 + RuntimeState.custom_font_vmo] = rxh
                                t1 = mem64[stack + frame.new_va]
                                mem64[t0 + RuntimeState.custom_font_va] = t1
                                t1 = mem64[stack + frame.new_mlen]
                                mem64[t0 + RuntimeState.custom_font_mlen] = t1
                                rxh = 0

                                addr @a0, term_state
                                addr @a1, font_svc
                                invoke core.recalc_metrics
                                invoke sync_pane_resizes
                                addr @t0, rstate
                                t1 = mem64[t0 + RuntimeState.prefs_win_ch]
                                if t1 ~= 0 then
                                    addr @t0, term_state
                                    movi @t1, core.State.prefs_dirty
                                    a0 = 1
                                    mem8[t0 + t1] = a0
                                end
                            else
                                a0 := rxh
                                a1 = mem64[stack + frame.new_va]
                                a2 = mem64[stack + frame.new_mlen]
                                invoke rt.free_vmo
                                rxh = 0
                            end
                        else
                            a0 := rxh
                            a1 = 0
                            a2 = 0
                            invoke rt.free_vmo
                            rxh = 0
                        end
                    end

                elseif kind == proto.EVENT_MENU_ACTION then
                    a0:32 = mem32[bufp + proto.Header.serial]
                    a1 = 0
                    invoke dispatch_menu_action

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    invoke close_prefs_window
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, rstate
                    t1 = 1
                    mem32[t0 + RuntimeState.should_exit] = t1:32
                end
            .done:
                if rxh ~= 0 then
                    a0 := rxh
                    a1 = 0
                    a2 = 0
                    invoke rt.free_vmo
                end
            end
            ret
        end

    // dispatch_menu_action(action_id, from_prefs) — routes Global Menu actions for BOTH main & Preferences windows!
    align 4
    dispatch_menu_action:
        do
            let act @ abi.s0, from_p @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(pout: u8[core.PointerOutcome.SIZE]), align 16
                act:32 := a0:32
                from_p:32 := a1:32

                if act:32 == proto.MENU_ACT_QUIT then
                    invoke close_prefs_window
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, rstate
                    t1 = 1
                    mem32[t0 + RuntimeState.should_exit] = t1:32
                elseif act:32 == proto.MENU_ACT_CLOSE_WINDOW then
                    if from_p:32 ~= 0 then
                        invoke close_prefs_window
                    else
                        invoke close_prefs_window
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, rstate
                        t1 = 1
                        mem32[t0 + RuntimeState.should_exit] = t1:32
                    end
                elseif act:32 == proto.MENU_ACT_PREFERENCES then
                    invoke open_prefs_window
                elseif act:32 == proto.MENU_ACT_ABOUT then
                    invoke usys.u_clock_monotonic
                    a2 := r0
                    addr @a0, term_state
                    a1 = 1
                    invoke core.show_info_toast
                    a0 = KEY_ZOOM_TIMER
                    a1 = 3500
                    invoke arm_timer
                elseif act:32 == proto.MENU_ACT_HELP then
                    invoke usys.u_clock_monotonic
                    a2 := r0
                    addr @a0, term_state
                    a1 = 2
                    invoke core.show_info_toast
                    a0 = KEY_ZOOM_TIMER
                    a1 = 4500
                    invoke arm_timer
                elseif act:32 == proto.MENU_ACT_MINIMIZE then
                    if from_p:32 ~= 0 then
                        addr @t0, rstate
                        a0 = mem64[t0 + RuntimeState.prefs_win_ch]
                        if a0 ~= 0 then
                            a1 = proto.REQUEST_MINIMIZE
                            invoke window.request_state
                        end
                    else
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.REQUEST_MINIMIZE
                        invoke window.request_state
                    end
                elseif act:32 == proto.MENU_ACT_HIDE then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 = proto.REQUEST_MINIMIZE
                    invoke window.request_state
                elseif act:32 == proto.MENU_ACT_FULLSCREEN then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 = proto.REQUEST_TOGGLE_MAX
                    invoke window.request_state
                elseif act:32 == proto.MENU_ACT_ZOOM_WINDOW then
                    movi @a0, proto.HANDLE_WINDOW
                    a1 = proto.REQUEST_TOGGLE_MAX
                    invoke window.request_state
                elseif act:32 == proto.MENU_ACT_NEW_WINDOW then
                    invoke request_new_window
                elseif act:32 == proto.MENU_ACT_CUSTOM_BASE + 1 then
                    // Close Tab
                    addr @a0, term_state
                    invoke core.close_active_tab
                    a0 := r0
                    a1 = 0
                    a2 = 0
                    invoke dispatch_outcome
                else
                    // Synthesize matching Terminal shortcut KeyEvent into core.on_key (zero duplication!)
                    a2 = 0
                    a3 = 0
                    if act:32 == proto.MENU_ACT_NEW_TAB then
                        a2 = 0x17
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_CUSTOM_BASE + 3 then
                        // Split Horizontally (Ctrl+Shift+O)
                        a2 = 0x12
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_CUSTOM_BASE + 4 then
                        // Split Vertically (Ctrl+Shift+E)
                        a2 = 0x08
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_CUSTOM_BASE + 5 then
                        // Close Pane (Ctrl+Shift+W)
                        a2 = 0x1A
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_COPY then
                        a2 = 0x06
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_PASTE then
                        a2 = 0x19
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_SELECT_ALL then
                        a2 = 0x04
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_FIND then
                        a2 = 0x09
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_CUSTOM_BASE + 2 then
                        a2 = 0x0E
                        a3 = devt.MOD_CTRL | devt.MOD_SHIFT
                    elseif act:32 == proto.MENU_ACT_ZOOM_IN then
                        a2 = 0x2E
                        a3 = devt.MOD_CTRL
                    elseif act:32 == proto.MENU_ACT_ZOOM_OUT then
                        a2 = 0x2D
                        a3 = devt.MOD_CTRL
                    elseif act:32 == proto.MENU_ACT_ZOOM_RESET then
                        a2 = 0x27
                        a3 = devt.MOD_CTRL
                    end
                    if a2 ~= 0 then
                        addr @t0, synth_key_ev
                        mem32[t0 + proto.KeyEvent.hid_code] = a2:32
                        t1 = 0
                        mem32[t0 + proto.KeyEvent.utf32] = t1:32
                        mem32[t0 + proto.KeyEvent.modifiers] = a3:32
                        t1 = devt.KEY_DOWN
                        mem32[t0 + proto.KeyEvent.key_flags] = t1:32
                        invoke usys.u_clock_monotonic
                        addr @t0, synth_key_ev
                        mem64[t0 + proto.KeyEvent.timestamp_ns] = r0

                        addr @a0, term_state
                        addr @a1, synth_key_ev
                        addr @a2, key_tx_buf
                        addr_stack @a3, frame.pout
                        invoke core.on_key

                        addr_stack @t0, frame.pout
                        a0:32 = mem32[t0 + core.PointerOutcome.action]
                        a1:32 = mem32[t0 + core.PointerOutcome.aux]
                        a2 = 0
                        invoke dispatch_outcome
                    end
                end
            end
            ret
        end

    // handle_prefs_event(buf_ptr, blen, rx_handle) — handles Porygon events on secondary Preferences OS window
    align 4
    handle_prefs_event:
        do
            let bufp @ abi.s0, blen @ abi.s1, kind @ abi.s2, rxh @ abi.s3, pch @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pout: u8[core.PointerOutcome.SIZE]), align 16
                bufp := a0
                blen := a1
                rxh := a2
                addr @t0, rstate
                pch = mem64[t0 + RuntimeState.prefs_win_ch]
                if pch == 0 then
                    goto .done
                end
                if blen <u proto.Header.SIZE then
                    goto .done
                end
                kind = mem16[bufp + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen <u proto.ConfigureEvent.SIZE then
                        goto .done
                    end
                    addr @t0, rstate
                    t1:32 = mem32[bufp + proto.Header.serial]
                    mem32[t0 + RuntimeState.prefs_cfg_serial] = t1:32

                    a0 := pch
                    a1:32 = mem32[bufp + proto.Header.serial]
                    invoke window.ack_configure

                    addr @a0, term_state
                    a1 := bufp
                    invoke core.prefs_configure

                    addr @a0, rstate
                    a0 += RuntimeState.prefs_pool
                    a1 := pch
                    a2:32 = mem32[bufp + proto.ConfigureEvent.native_width]
                    a3:32 = mem32[bufp + proto.ConfigureEvent.native_height]
                    a4 = 64
                    a5 = 64
                    invoke rt.ensure_pool_size

                elseif kind == proto.EVENT_FRAME_SHOWN then
                    addr @a0, rstate
                    a0 += RuntimeState.prefs_pool
                    a1:32 = mem32[bufp + proto.Header.serial]
                    invoke rt.pool_on_frame_shown_serial

                elseif kind == proto.EVENT_BUFFER_RELEASED then
                    addr @a0, rstate
                    a0 += RuntimeState.prefs_pool
                    invoke rt.retire_old_pool

                elseif kind == proto.EVENT_FOCUS then
                    a1:32 = mem32[bufp + proto.Header.aux]
                    addr @a0, term_state
                    invoke core.prefs_set_focus

                elseif kind == proto.EVENT_POINTER then
                    if blen <u proto.PointerEvent.SIZE then
                        goto .done
                    end
                    invoke usys.u_clock_monotonic
                    a3 := r0
                    addr @a0, term_prefs
                    addr @a1, term_state
                    a2 := bufp
                    addr_stack @a4, frame.pout
                    invoke tchrome.prefs_on_pointer

                    addr_stack @t0, frame.pout
                    t1:32 = mem32[t0 + core.PointerOutcome.action]
                    if t1:32 == core.ACTION_CLOSE_PREFS then
                        invoke close_prefs_window
                    elseif t1:32 == core.ACTION_TOGGLE_MAX then
                        a0 := pch
                        a1 = proto.REQUEST_TOGGLE_MAX
                        invoke window.request_state
                    elseif t1:32 == core.ACTION_MINIMIZE then
                        a0 := pch
                        a1 = proto.REQUEST_MINIMIZE
                        invoke window.request_state
                    elseif t1:32 == core.ACTION_BEGIN_MOVE then
                        a0 := pch
                        a1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                        invoke window.begin_move
                    elseif t1:32 == core.ACTION_BEGIN_RESIZE then
                        a0 := pch
                        a1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                        a2:32 = mem32[t0 + core.PointerOutcome.aux]
                        invoke window.begin_resize
                    elseif t1:32 == core.ACTION_RECONFIG_METRICS then
                        addr @a0, term_state
                        addr @t0, render_res
                        a1 = mem64[t0 + core.RenderResources.fonts]
                        invoke core.recalc_metrics
                        invoke sync_config_saves
                        invoke sync_pane_lifecycle
                    elseif t1:32 ~= core.ACTION_NONE then
                        invoke sync_config_saves
                        invoke sync_pane_lifecycle
                    end

                elseif kind == proto.EVENT_KEY then
                    if blen <u proto.KeyEvent.SIZE then
                        goto .done
                    end
                    addr @a0, term_prefs
                    addr @a1, term_state
                    a2 := bufp
                    addr_stack @a3, frame.pout
                    invoke tchrome.prefs_on_key

                    addr_stack @t0, frame.pout
                    t1:32 = mem32[t0 + core.PointerOutcome.action]
                    if t1:32 == core.ACTION_CLOSE_PREFS then
                        invoke close_prefs_window
                    elseif t1:32 == core.ACTION_CLOSE then
                        invoke close_prefs_window
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, rstate
                        t1 = 1
                        mem32[t0 + RuntimeState.should_exit] = t1:32
                    end

                elseif kind == proto.EVENT_MENU_ACTION then
                    a0:32 = mem32[bufp + proto.Header.serial]
                    a1 = 1
                    invoke dispatch_menu_action

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    invoke close_prefs_window
                end
            .done:
                if rxh ~= 0 then
                    a0 := rxh
                    a1 = 0
                    a2 = 0
                    invoke rt.free_vmo
                end
            end
            ret
        end

    // ---- Entry Point ----
    align 4
    _start:
        do
            let ev_cnt @ abi.s0, ev_idx @ abi.s1, ev_key @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Initialize multi-inner-window Terminal core & load shared RO font/icon VMOs
            addr @a0, term_state
            invoke core.init
            invoke init_assets

            // 2. Create master Port (capacity 64, 0% idle CPU) and bind HANDLE_WINDOW
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = ipc.PORT_MAX_CQ
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit_now
            end
            addr @t0, rstate
            mem64[t0 + RuntimeState.port_h] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            movi @a2, proto.HANDLE_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_WINDOW
            a5 = 0
            invoke usys.u_syscall5

            // 3. Probe Slot 9 (HANDLE_SHELL_BROKER ChannelEnd) & Slot 7 (legacy ByteStream fallback)
            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, HANDLE_SHELL_BROKER
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_CHANNEL_END then
                    a0 = sc.SYS_PORT_CREATE
                    movi @a1, proto.HANDLE_SELF_JOB
                    a2 = 4
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, rstate
                        mem64[t0 + RuntimeState.broker_port_h] = r0
                        a1 := r0
                        a0 = sc.SYS_PORT_BIND
                        movi @a2, HANDLE_SHELL_BROKER
                        a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                        a4 = 1
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @t0, rstate
                            t1 = 1
                            mem32[t0 + RuntimeState.has_broker] = t1:32
                        end
                    end
                end
            end

            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, HANDLE_SHELL_IO
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_BYTE_STREAM then
                    addr @t0, rstate
                    t1 = 1
                    mem32[t0 + RuntimeState.has_legacy_shell] = t1:32
                end
            end

            // 3b. Probe canonical Slot 8 (HANDLE_STORAGE ChannelEnd) & load TOML configs!
            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, HANDLE_STORAGE
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_CHANNEL_END then
                    addr @t0, rstate
                    t1 = 1
                    mem32[t0 + RuntimeState.has_storage] = t1:32
                    invoke load_persisted_configs
                end
            end

            // Initialize Milotic UIML + CSS main-window chrome (HeaderBar, TabBar, SearchBar)
            addr @a0, term_ui_tree
            addr @a1, term_ui_nodes
            movi @a2, tchrome.TERM_UI_NODES
            addr @a3, term_ui_strings
            movi @a4, tchrome.TERM_UI_STRINGS
            invoke milotic.init_tree

            addr @a0, term_ui_sheet
            addr @a1, term_ui_rules
            movi @a2, tchrome.TERM_UI_RULES
            addr @a3, term_ui_decls
            movi @a4, tchrome.TERM_UI_DECLS
            invoke milotic.init_stylesheet

            addr @a0, term_ui_sheet
            addr @a1, term_ui_tracks
            movi @a2, tchrome.TERM_UI_TRACKS
            invoke milotic.set_stylesheet_tracks

            addr @a3, open_req
            addr @t0, term_uiml_start
            addr @t1, term_uiml_end
            t1 -= t0
            mem64[a3 + tchrome.TermChromeAssets.uiml_ptr] = t0
            mem64[a3 + tchrome.TermChromeAssets.uiml_len] = t1
            addr @t0, sys_css_start
            addr @t1, sys_css_end
            t1 -= t0
            mem64[a3 + tchrome.TermChromeAssets.sys_css_ptr] = t0
            mem64[a3 + tchrome.TermChromeAssets.sys_css_len] = t1
            addr @t0, term_css_start
            addr @t1, term_css_end
            t1 -= t0
            mem64[a3 + tchrome.TermChromeAssets.app_css_ptr] = t0
            mem64[a3 + tchrome.TermChromeAssets.app_css_len] = t1

            addr @a0, term_chrome
            addr @a1, term_ui_tree
            addr @a2, term_ui_sheet
            invoke tchrome.init

            // Initialize Milotic UIML + CSS secondary Preferences window (reusing shared term_ui_sheet!)
            addr @a0, term_prefs_tree
            addr @a1, term_prefs_nodes
            movi @a2, tchrome.TERM_PREFS_NODES
            addr @a3, term_prefs_strings
            movi @a4, tchrome.TERM_PREFS_STRINGS
            invoke milotic.init_tree

            addr @a0, term_prefs
            addr @a1, term_prefs_tree
            addr @a2, term_ui_sheet
            addr @a3, term_prefs_uiml_start
            addr @a4, term_prefs_uiml_end
            a4 -= a3
            invoke tchrome.prefs_init

            // Spawn Pane 0's real shell.exe immediately and handle optional launch `cd` arg
            invoke sync_pane_lifecycle
            invoke send_launch_cd

            // 4. Open pure-CSD toplevel Terminal window (1024x700 logical, min 600x400)
            addr @a1, open_req
            a0 = 0
            t0 = 0
            while a0 <u proto.OpenRequest.SIZE do
                mem64[a1 + a0] = t0
                a0 += 8
            end
            t0 = proto.ROLE_WINDOW
            mem32[a1 + proto.OpenRequest.role] = t0:32
            t0 = 6
            mem32[a1 + proto.OpenRequest.corner_radius] = t0:32
            t0 = 1024
            mem32[a1 + proto.OpenRequest.width] = t0:32
            t0 = 700
            mem32[a1 + proto.OpenRequest.height] = t0:32
            t0 = 600
            mem32[a1 + proto.OpenRequest.min_width] = t0:32
            t0 = 400
            mem32[a1 + proto.OpenRequest.min_height] = t0:32
            t0 = proto.FLAG_RESIZABLE | proto.FLAG_CLOSABLE | proto.FLAG_MAXIMIZABLE | proto.FLAG_PREMUL_ALPHA | proto.FLAG_ROUNDED_CLIP
            mem32[a1 + proto.OpenRequest.surface_flags] = t0:32
            t0 = 8
            mem32[a1 + proto.OpenRequest.title_len] = t0:32
            t0 = 13
            mem32[a1 + proto.OpenRequest.app_id_len] = t0:32

            addr @a2, str_init_title
            a3 := a1
            a3 += proto.OpenRequest.title
            a0 = 0
            while a0 <u 8 do
                t0 = mem8[a2 + a0]
                mem8[a3 + a0] = t0
                a0 += 1
            end

            addr @a2, str_app_id
            a3 := a1
            a3 += proto.OpenRequest.app_id
            a0 = 0
            while a0 <u 13 do
                t0 = mem8[a2 + a0]
                mem8[a3 + a0] = t0
                a0 += 1
            end

            movi @a0, proto.HANDLE_WINDOW
            invoke window.open
            movi @a0, proto.HANDLE_WINDOW
            invoke publish_global_menu

            // 5. Single-Port Blocking Event Loop (0% Idle CPU)
        .wait_loop:
            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end

            invoke ensure_anim_timer

            addr @t0, rstate
            a0 = sc.SYS_PORT_WAIT
            a1 = mem64[t0 + RuntimeState.port_h]
            addr @a2, port_evs
            a3 = 16
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .wait_loop
            end

            // Dispatch fired timers & per-pane shell I/O events
            ev_cnt := r0
            ev_idx = 0
            while ev_idx <u ev_cnt do
                t0 := ev_idx
                t0 <<= 6
                addr @t1, port_evs
                t0 += t1
                ev_key = mem64[t0 + ipc.PortEvent.user_key]
                a1 = mem64[t0 + ipc.PortEvent.req_id]
                if ev_key == KEY_ZOOM_TIMER then
                    addr @a0, rstate
                    a0 += RuntimeState.zoom_timer
                    invoke rt.anim_timer_on_fired
                    if r0 ~= 0 then
                        invoke usys.u_clock_monotonic
                        a2 := r0
                        addr @a0, term_state
                        a1 = KEY_ZOOM_TIMER
                        invoke core.on_timer
                    end
                elseif ev_key == KEY_ALT_BADGE_TIMER then
                    addr @a0, rstate
                    a0 += RuntimeState.alt_timer
                    invoke rt.anim_timer_on_fired
                    if r0 ~= 0 then
                        invoke usys.u_clock_monotonic
                        a2 := r0
                        addr @a0, term_state
                        a1 = KEY_ALT_BADGE_TIMER
                        invoke core.on_timer
                    end
                elseif ev_key == KEY_ANIM_TIMER then
                    addr @a0, rstate
                    a0 += RuntimeState.anim_timer
                    invoke rt.anim_timer_on_fired
                    if r0 ~= 0 then
                        invoke usys.u_clock_monotonic
                        a1 := r0
                        addr @a0, term_state
                        invoke core.on_anim_tick

                        invoke usys.u_clock_monotonic
                        a3 := r0
                        addr @a0, term_chrome
                        addr @a1, term_prefs
                        addr @a2, term_state
                        invoke tchrome.chrome_tick_anim
                    end
                elseif ev_key >=u KEY_PANE_IO_BASE then
                    a0 := ev_key
                    a0 -= KEY_PANE_IO_BASE
                    if a0 <u core.MAX_PANES then
                        invoke drain_pane_stream
                    end
                end
                ev_idx += 1
            end

            // Drain all queued Porygon window events
        .drain_window:
            movi @a0, proto.HANDLE_WINDOW
            addr @a1, ev_rx_buf
            movi @a2, ipc.CHAN_MAX_MSG_BYTES
            addr @a3, rx_handle
            invoke window.receive_event
            t0 = err.ERR_AGAIN
            if r1 == t0 then
                goto .drain_prefs
            end
            if r1 ~= err.OK then
                goto .exit_now
            end
            a1 := r0
            addr @a0, ev_rx_buf
            addr @t0, rx_handle
            a2 = mem64[t0]
            invoke handle_window_event
            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end
            goto .drain_window

        .drain_prefs:
            addr @t0, rstate
            a0 = mem64[t0 + RuntimeState.prefs_win_ch]
            if a0 == 0 then
                goto .drain_panes
            end
            addr @a1, ev_rx_buf
            movi @a2, ipc.CHAN_MAX_MSG_BYTES
            addr @a3, rx_handle
            invoke window.receive_event
            t0 = err.ERR_AGAIN
            if r1 == t0 then
                goto .drain_panes
            end
            if r1 ~= err.OK then
                // Preferences window peer closed -> cleanly tear down only Preferences, keep Terminal alive!
                invoke close_prefs_window
                goto .drain_panes
            end
            a1 := r0
            addr @a0, ev_rx_buf
            addr @t0, rx_handle
            a2 = mem64[t0]
            invoke handle_prefs_event
            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_now
            end
            goto .drain_prefs

        .drain_panes:
            // Also non-blockingly drain any newly spawned pane streams so banners appear on frame 0
            ev_idx = 0
            while ev_idx <u core.MAX_PANES do
                addr @t0, pane_io
                t1 = mem64[t0 + ev_idx * 8]
                if t1 ~= 0 then
                    a0 := ev_idx
                    invoke drain_pane_stream
                end
                ev_idx += 1
            end

            invoke sync_cursor
            invoke flush_frame
            invoke flush_prefs_frame
            goto .wait_loop

        .exit_now:
            invoke close_prefs_window

            ev_idx = 0
            while ev_idx <u core.MAX_PANES do
                a0 := ev_idx
                invoke teardown_pane
                ev_idx += 1
            end

            addr @t0, rstate
            a0 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_h]
            a1 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_va]
            a2 = mem64[t0 + RuntimeState.pool + rt.SurfacePool.vmo_bytes]
            invoke rt.free_vmo

            addr @a0, rstate
            invoke rt.retire_old_pool

            addr @t0, rstate
            a0 = mem64[t0 + RuntimeState.custom_font_vmo]
            a1 = mem64[t0 + RuntimeState.custom_font_va]
            a2 = mem64[t0 + RuntimeState.custom_font_mlen]
            invoke rt.free_vmo

            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
        .spin:
            a0 = sc.SYS_THREAD_YIELD
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            goto .spin
        end

    emit usys.text
    emit mem.text
    emit toml.text
    emit unicode.text
    emit storage.text
    emit shcfg.text
    emit tcfg.text
    emit blit.text
    emit deflate.text
    emit codec.text
    emit png.text
    emit vt.text
    emit math.text
    emit color.text
    emit motion.text
    emit surface.text
    emit effects.text
    emit font.text
    emit vector.text
    emit window.text
    emit gmenu.text
    emit rt.text
    emit ui.text
    emit mtypes.text
    emit msink.text
    emit muiml.text
    emit mcss.text
    emit mlay.text
    emit mprev.text
    emit mren.text
    emit milotic.text
    emit core.text
    emit tchrome.text
end
