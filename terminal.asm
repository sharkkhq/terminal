// user/apps/terminal/terminal.asm — Standalone Native Hydro Terminal.app Executable (EXE1, Dual-Arch, 100% PIC, Strict W^X)
// Handles (Spec 14 §5):
//   Slot 0..2: Self Proc / VmSpace / Job
//   Slot 3:    HANDLE_WINDOW (ChannelEnd to porygon.exe)
//   Slot 4:    HANDLE_FONTS  (RO VmObj of fonts.glyf — supports raw or 8-byte length prefix)
//   Slot 5:    HANDLE_ICONS  (RO VmObj of icons.vpk / core_icons.vpk — supports raw or 8-byte length prefix)
//   Slot 7:    HANDLE_SHELL_IO (optional ByteStream to shell.exe console)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/unicode.asm" as unicode
import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "std/enc/codec.asm" as codec
import "std/gfx/png.asm" as png
import "std/tui/vt.asm" as vt
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/motion.asm" as motion
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/vex/vector.asm" as vector
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window
import "user/lib/emerald/runtime.asm" as rt
import "user/apps/terminal/terminal_core.asm" as core

export _start

// ============================================================================
// Constants & Runtime State Layout
// ============================================================================

HANDLE_SHELL_IO     = (1 << 16) | 7
KEY_WINDOW          = 1
KEY_SHELL           = 2
KEY_ZOOM_TIMER      = 3
KEY_ALT_BADGE_TIMER = 4
KEY_ANIM_TIMER      = 5
ANIM_FRAME_NS       = 16000000
NS_PER_MS           = 1000000
FONT_CACHE_BYTES    = 262144                // >= font.MIN_CACHE_BYTES (192,512 B)
VEC_SCRATCH_BYTES   = 524288                // 512 KiB VEX icon rasterizer scratch (>= vec.MIN_SCRATCH_BYTES)

struct RuntimeState, layout=c
    pool:             rt.SurfacePool        // +0x000 (376 B: backing VmObj, old pool, native_w/h, cursor, frame pacing, prev_dirty_rects, pending_serial)
    port_h:           u64                   // +0x170
    fonts_va:         u64                   // +0x178 prefix-stripped Slot 4 data_ptr from rt.map_ro_asset_vmo (fallback only, never unmapped)
    fonts_map_len:    u64                   // +0x180 prefix-stripped Slot 4 data_len from rt.map_ro_asset_vmo (fallback only, never unmapped)
    icons_va:         u64                   // +0x188
    icons_map_len:    u64                   // +0x190
    zoom_timer:       rt.AnimTimer          // +0x198 (24 B)
    alt_timer:        rt.AnimTimer          // +0x1B0 (24 B)
    anim_timer:       rt.AnimTimer          // +0x1C8 (24 B)
    config_serial:    u32                   // +0x1E0
    has_fonts:        u32                   // +0x1E4
    has_shell:        u32                   // +0x1E8
    should_exit:      u32                   // +0x1EC
    custom_font_vmo:  u64                   // +0x1F0
    custom_font_va:   u64                   // +0x1F8
    custom_font_mlen: u64                   // +0x200
end
assert RuntimeState.SIZE == 0x210
assert RuntimeState.ALIGN == 8

// ============================================================================
// Read-Only Data & BSS
// ============================================================================

STR_PROMPT_LEN     = 31

region rodata, alloc, align=8
    str_init_title: byte "Terminal", 0
    str_app_id:     byte "ruby.terminal", 0
    str_bs_echo:    byte 8, ' ', 8, 0
    str_bp_start:   byte 0x1B, "[200~", 0
    str_bp_end:     byte 0x1B, "[201~", 0
    str_prompt:     byte "\n", 0x1B, "[1;32mruby", 0x1B, "[0m:", 0x1B, "[1;34m~", 0x1B, "[0m$ "
    assert $ - str_prompt == STR_PROMPT_LEN
    byte 0

    emit unicode.rodata
    emit deflate.rodata
    emit codec.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vector.rodata
    emit core.rodata
end

region bss, write, nobits, align=16
    rstate:          reserve u8[RuntimeState.SIZE]
    render_res:      reserve u8[core.RenderResources.SIZE]
    term_state:      reserve u8[core.State.SIZE]
    term_cells:      reserve u8[core.MAX_TABS * core.MAX_CELLS * core.Cell.SIZE]
    term_scrollback: reserve u8[core.MAX_TABS * core.SCROLLBACK_CELLS * core.Cell.SIZE]
    term_alt_cells:  reserve u8[core.MAX_TABS * core.MAX_CELLS * core.Cell.SIZE]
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

contract flush_frame
    inputs    none
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 4096
    stack_net 0
end

contract write_raw_shell
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

contract write_shell_bytes
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 4608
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
    stack_max 4864
    stack_net 0
end

contract dispatch_outcome
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 5120
    stack_net 0
end

contract drain_shell_stream
    inputs    none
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
    stack_max 5120
    stack_net 0
end

contract handle_window_event
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.volatile_gp, abi.syscall_clobbers, flags
    stack_max 6144
    stack_net 0
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // init_assets() — maps optional Slot 4 (fonts.glyf) and Slot 5 (icons.vpk) into render_res via rt.map_ro_asset_vmo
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

                // 1. Slot 4: HANDLE_FONTS (GLYF1)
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

                // 2. Slot 5: HANDLE_ICONS (VPK2)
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

    // flush_frame() — repaints dirty terminal rows/chrome into the inactive back slot (zero front-buffer writes)
    // and submits inline DamageRects via window.present_damage under 1-frame-in-flight pacing.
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
                t1:32 = mem32[t0 + core.State.title_changed]
                if t1:32 ~= 0 then
                    a0 = 0
                    mem32[t0 + core.State.title_changed] = a0:32
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := t0
                    a1 += core.State.title
                    a2:32 = mem32[t0 + core.State.title_len]
                    invoke window.set_title
                end

                // Check if anything is dirty (or a newly swapped pool requires initial full paint)
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.fresh_pool]
                if t1:32 ~= 0 then
                    addr @t0, term_state
                    movi @t1, core.State.dirty_full
                    t0 += t1
                    a0 = 1
                    mem32[t0] = a0:32
                else
                    addr @a0, term_state
                    invoke core.has_dirty
                    if r0 == 0 then
                        goto .done
                    end
                end

                // 1-frame-in-flight pacing: defer WITHOUT clearing dirty flags until EVENT_FRAME_SHOWN
                invoke usys.u_clock_monotonic
                now_ns := r0
                addr @a0, rstate
                a1 := now_ns
                invoke rt.pool_can_present
                if r0 == 0 then
                    goto .done
                end

                // Acquire inactive back slot: full repaint skips memcpy; incremental repaint syncs front -> back
                addr @a0, term_state
                invoke core.needs_full_repaint
                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.pool + rt.SurfacePool.fresh_pool]
                t1 |= r0
                addr @a0, rstate
                if t1 ~= 0 then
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

                addr @a0, term_state
                addr_stack @a1, frame.surf
                addr @a2, render_res
                addr @a3, damage_rects
                invoke core.render_frame
                // Sign-extend i32 return (-1 = nothing dirty, 0 = full, 1..16 = damage rects)
                r0 = sext32(r0)
                if r0 <s 0 then
                    goto .done
                end
                dmg_cnt := r0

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

    // write_raw_shell(ptr, len) — writes bytes directly to HANDLE_SHELL_IO
    align 4
    write_raw_shell:
        do
            let src @ abi.s0, slen @ abi.s1, sent @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                src := a0
                slen := a1
                sent = 0
                while sent <u slen do
                    a0 = sc.SYS_STREAM_WRITE
                    movi @a1, HANDLE_SHELL_IO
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
            end
            ret
        end

    // write_shell_bytes(ptr, len) — sends bytes to HANDLE_SHELL_IO (when active tab owns shell) or echoes locally
    align 4
    write_shell_bytes:
        do
            let src @ abi.s0, slen @ abi.s1, sent @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                src := a0
                slen := a1

                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_shell]
                if t1:32 ~= 0 then
                    addr @a0, term_state
                    invoke core.active_tab_is_shell
                    if r0 ~= 0 then
                        a0 := src
                        a1 := slen
                        invoke write_raw_shell
                        goto .done
                    end
                end

                // Local scratch / offline echo for secondary tabs or standalone mode
                sent = 0
                while sent <u slen do
                    t0 = mem8[src + sent]
                    if t0 == 0x0D then
                        addr @a0, term_state
                        addr @a1, str_prompt
                        a2 = STR_PROMPT_LEN
                        invoke core.feed_bytes
                    elseif t0 == 0x0A then
                        addr @a0, term_state
                        addr @a1, str_prompt
                        a2 = STR_PROMPT_LEN
                        invoke core.feed_bytes
                    elseif t0 == 0x7F then
                        addr @a0, term_state
                        addr @a1, str_bs_echo
                        a2 = 3
                        invoke core.feed_bytes
                    elseif t0 >=u 0x20 then
                        addr @a0, term_state
                        a1 := src
                        a1 += sent
                        a2 = 1
                        invoke core.feed_bytes
                    end
                    sent += 1
                end
            .done:
            end
            ret
        end

    // sync_cursor() — reports cursor shape changes to Porygon via shared rt.sync_cursor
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

    // cancel_timer(timer_key) — cancels pending one-shot Port timer if armed (0% idle CPU)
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

    // arm_timer(timer_key, delay_ms) — cancels any prior instance and arms one-shot rt.AnimTimer
    align 4
    arm_timer:
        do
            let tkey @ abi.s0, dms @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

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

    // ensure_anim_timer() — syncs one-shot 16 ms KEY_ANIM_TIMER via rt.AnimTimer (0% idle CPU)
    align 4
    ensure_anim_timer:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, align 16
                addr @a0, term_state
                invoke core.is_animating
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

    // commit_staged_paste() — drains sanitized staged paste bytes and writes to shell (honoring bracketed paste)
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
                        invoke write_shell_bytes
                    end
                    addr @a0, clip_buf
                    a1 := plen
                    invoke write_shell_bytes
                    if use_bp ~= 0 then
                        addr @a0, str_bp_end
                        a1 = 6
                        invoke write_shell_bytes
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
                        invoke write_shell_bytes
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
                end
            end
            ret
        end

    // drain_shell_stream() — reads all available bytes from HANDLE_SHELL_IO (end-of-batch flush_frame repaints once)
    align 4
    drain_shell_stream:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, align 16
            .read_more:
                a0 = sc.SYS_STREAM_READ
                movi @a1, HANDLE_SHELL_IO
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
                    // Peer closed or stream error -> unbind from Port (0% idle CPU) & stay open in offline state
                    addr @t0, rstate
                    t1 = 0
                    mem32[t0 + RuntimeState.has_shell] = t1:32
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a0 = sc.SYS_PORT_BIND
                    movi @a2, HANDLE_SHELL_IO
                    a3 = 0
                    a4 = KEY_SHELL
                    a5 = ipc.PORT_BIND_UNBIND
                    invoke usys.u_syscall5
                    goto .finish
                end
                if r0 == 0 then
                    // Clean EOF on ByteStream -> unbind from Port so PORT_WAIT never spins 100% CPU
                    addr @t0, rstate
                    t1 = 0
                    mem32[t0 + RuntimeState.has_shell] = t1:32
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a0 = sc.SYS_PORT_BIND
                    movi @a2, HANDLE_SHELL_IO
                    a3 = 0
                    a4 = KEY_SHELL
                    a5 = ipc.PORT_BIND_UNBIND
                    invoke usys.u_syscall5
                    goto .finish
                end
                a2 := r0
                addr @a0, term_state
                addr @a1, shell_rx_buf
                invoke core.feed_shell_bytes

                // Flush any VT response generated by DSR (e.g. CSI 6n -> ESC[row;colR)
                addr @a0, term_state
                addr @a1, key_tx_buf
                a2 = 64
                invoke core.take_reply
                if r0 ~= 0 then
                    a1 := r0
                    addr @a0, key_tx_buf
                    invoke write_raw_shell
                end
                goto .read_more

            .finish:
            end
            ret
        end

    // send_launch_cd() — reads optional HANDLE_LAUNCH_ARGS (Slot 10) and writes sanitized "cd <arg>\n" to HANDLE_SHELL_IO
    align 4
    send_launch_cd:
        do
            let alen @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, locals(arg_buf: u8[256], cmd_buf: u8[264]), align 16
                addr_stack @a0, frame.arg_buf
                a1 = 255
                invoke rt.read_launch_arg
                if r0 == 0 then
                    goto .done
                end
                alen := r0

                addr @t0, rstate
                t1:32 = mem32[t0 + RuntimeState.has_shell]
                if t1:32 == 0 then
                    goto .done
                end

                // Reject any control character (< 0x20 or 0x7F) to prevent command injection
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

                // Build "cd " + arg + "\n"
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

                a0 := a1
                a1 := alen
                a1 += 4
                invoke write_raw_shell
            .done:
            end
            ret
        end

    // handle_drop_payload(arg0=ptr, arg1=len) — strips control chars (< 0x20, 0x7F) and pastes into active shell
    align 4
    handle_drop_payload:
        do
            let src @ abi.s0, slen @ abi.s1, wlen @ abi.s2, idx @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1
            let t0 @ abi.t0, t1 @ abi.t1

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
                    invoke write_shell_bytes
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
                    a2 := r0
                    addr @a0, term_state
                    a1 := bufp
                    addr_stack @a3, frame.pout
                    invoke core.on_pointer

                    addr_stack @t0, frame.pout
                    a0:32 = mem32[t0 + core.PointerOutcome.action]
                    a1:32 = mem32[t0 + core.PointerOutcome.aux]
                    a2:32 = mem32[bufp + proto.PointerEvent.press_serial]
                    invoke dispatch_outcome

                elseif kind == proto.EVENT_KEY then
                    if blen <u proto.KeyEvent.SIZE then
                        goto .done
                    end
                    addr @a0, term_state
                    a1 := bufp
                    addr @a2, key_tx_buf
                    addr_stack @a3, frame.pout
                    invoke core.on_key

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

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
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

    // ---- Entry Point ----
    align 4
    _start:
        do
            let ev_cnt @ abi.s0, ev_idx @ abi.s1, ev_key @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Initialize VT500 terminal grid & load optional shared RO font/icon VMOs
            addr @a0, term_state
            addr @a1, term_cells
            addr @a2, term_scrollback
            addr @a3, term_alt_cells
            invoke core.init
            invoke init_assets

            // 2. Create single master Port (0% idle CPU) and bind HANDLE_WINDOW
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = 16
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

            // 3. Probe optional Slot 7 (HANDLE_SHELL_IO ByteStream)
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
                    mem32[t0 + RuntimeState.has_shell] = t1:32
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a0 = sc.SYS_PORT_BIND
                    movi @a2, HANDLE_SHELL_IO
                    a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    a4 = KEY_SHELL
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end

            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.has_shell]
            if t1:32 == 0 then
                addr @a0, term_state
                invoke core.write_offline_banner
            end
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

            // Dispatch any fired one-shot timers (Zoom overlay 1500ms / Alt badges 500ms / 16ms Anim tick)
            ev_cnt := r0
            ev_idx = 0
            while ev_idx <u ev_cnt do
                t0 := ev_idx
                t0 <<= 6                    // * ipc.PortEvent.SIZE (64)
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
                goto .check_shell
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

        .check_shell:
            addr @t0, rstate
            t1:32 = mem32[t0 + RuntimeState.has_shell]
            if t1:32 ~= 0 then
                invoke drain_shell_stream
            end
            // Coalesce cursor & frame presentation to ONCE per wake batch
            invoke sync_cursor
            invoke flush_frame
            goto .wait_loop

        .exit_now:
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
    emit unicode.text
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
    emit rt.text
    emit core.text
end
