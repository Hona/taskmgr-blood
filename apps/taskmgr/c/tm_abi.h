#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// ============================================================================
// Frozen C23 <-> Blood FFI contract for Blood Task Manager (`taskmgr`)
// ============================================================================

// Return bits from tm_init()
#define TM_INIT_ALREADY_RUNNING  (1ULL << 0)
#define TM_INIT_OPAQUE           (1ULL << 1)
#define TM_INIT_NAV_OPEN         (1ULL << 2)
#define TM_INIT_HEADLESS         (1ULL << 3)
#define TM_INIT_MOCK_FAILED      (1ULL << 4)
#define TM_INIT_TAB_SHIFT        8
#define TM_INIT_SUB_SHIFT        16

// Max icon slots (must fit comfortably inside pkg/ui MAX_IMAGES = 256)
#define TM_ICON_SLOTS            200u
#define TM_ICON_APP_LOGO         1u   // Task Manager app window icon (24x24)
#define TM_ICON_DEFAULT_EXE      2u   // Miniature white window with blue header (24x24)
#define TM_ICON_FIRST_PROC       3u   // Dynamic extracted HICON slots [3..198]
#define TM_ICON_SERVICE          199u // Built-in Windows service double-gear icon (24x24)

// History ring length
#define TM_HIST_LEN              60u
#define TM_MAX_CORES             128u
#define TM_MAX_DISKS             16u
#define TM_MAX_NETS              16u
#define TM_MAX_GPUS              8u

// ----------------------------------------------------------------------------
// Categories for tm_get_i64(cat, a, b)
// ----------------------------------------------------------------------------
enum {
    // Global / window / input state
    TM_I_WIN_MAXIMIZED       = 1,   // 0/1
    TM_I_WIN_W_PT            = 2,   // current logical width
    TM_I_WIN_H_PT            = 3,   // current logical height
    TM_I_RCLICK_SEQ          = 4,   // monotonic right-click counter
    TM_I_RCLICK_X            = 5,   // logical pt (x16 fixed or int pt)
    TM_I_RCLICK_Y            = 6,   // logical pt
    TM_I_DBLCLICK_SEQ        = 7,   // monotonic double-click counter
    TM_I_DBLCLICK_X          = 8,
    TM_I_DBLCLICK_Y          = 9,
    TM_I_ACCENT_RGB          = 10,  // 0x00RRGGBB Windows accent color (or accent light)
    TM_I_DARK_MODE           = 11,  // 0/1
    TM_I_OS_BUILD            = 12,
    TM_I_DPI_PERCENT         = 13,  // e.g. 150
    TM_I_SCROLL_WHEEL_SEQ    = 14,
    TM_I_SCROLL_WHEEL_DY     = 15,  // signed notches * 120
    TM_I_MOUSE_X             = 16,  // logical pt
    TM_I_MOUSE_Y             = 17,  // logical pt
    TM_I_EXT_TAB_SEQ         = 18,  // external tab-switch request (WM_APP or single-instance)
    TM_I_EXT_TAB_VAL         = 19,
    TM_I_EXT_SUB_VAL         = 20,
    TM_I_IS_ELEVATED         = 21,  // 0/1
    TM_I_ALWAYS_ON_TOP       = 22,  // 0/1
    TM_I_HOVER_MIN           = 23,
    TM_I_HOVER_MAX           = 24,
    TM_I_HOVER_CLOSE         = 25,
    TM_I_KEY_SEQ             = 30,  // pending key sequence / count
    TM_I_KEY_CODE            = 31,  // pop next key code from 64-entry ring (-1 if empty)
    TM_I_EXT_TAB_VALID       = 32,  // 0/1
    TM_I_EXT_SUB_VALID       = 33,  // 0/1
    TM_I_TRAY_OPT_SEQ        = 34,  // incremented on tray menu toggle
    TM_I_CTRL_HELD           = 35,  // 0/1
    TM_I_EXT_RUN_NEW_SEQ     = 36,  // incremented on forwarded /n
    TM_I_EXT_NAV_VALID       = 37,  // 0/1
    TM_I_EXT_NAV_VAL         = 38,  // 0/1
    TM_I_LAST_MSG_SEQ        = 39,  // incremented on every tm_win_set_last_msg(_ex)
    TM_I_LAST_MSG_IS_ERR     = 40,  // 0=info, 1=error
    TM_I_LBTN_DOWN           = 42,  // 0/1 left mouse button currently held
    TM_I_DETAIL_ROW_IDX      = 43,  // a = pid -> visible row index in details (-1 if absent)
    TM_I_SVC_ROW_IDX_PID     = 44,  // a = pid -> first visible row index in services (-1 if absent)
    TM_I_HWHEEL_SEQ          = 45,  // horizontal wheel sequence
    TM_I_HWHEEL_DX           = 46,  // accumulated horizontal wheel delta (notches * 120)
    TM_I_SAVED_OPT           = 400, // a = SavedSettings slot -> persisted value

    // Counts (after current filter & sort)
    TM_I_PROC_ROW_COUNT      = 100, // visible flattened rows (including section headers & expanded children)
    TM_I_PROC_TOTAL          = 101,
    TM_I_PROC_APPS_COUNT     = 102,
    TM_I_PROC_BG_COUNT       = 103,
    TM_I_PROC_WIN_COUNT      = 104,
    TM_I_DETAIL_COUNT        = 105,
    TM_I_SERVICE_COUNT       = 106,
    TM_I_STARTUP_COUNT       = 107,
    TM_I_USER_ROW_COUNT      = 108, // user headers + expanded child procs
    TM_I_HISTORY_COUNT       = 109,
    TM_I_DISK_COUNT          = 110,
    TM_I_NET_COUNT           = 111,
    TM_I_GPU_COUNT           = 112,
    TM_I_CPU_LOGICAL_COUNT   = 113,
    TM_I_CPU_CORE_COUNT      = 114,
    TM_I_CPU_SOCKET_COUNT    = 115,
    TM_I_TOTAL_THREADS       = 116,
    TM_I_TOTAL_HANDLES       = 117,
    TM_I_ICON_DIRTY_COUNT    = 118, // number of icon slots with new rev
    TM_I_ICON_REV            = 119, // a = slot -> rev

    // Processes flattened row a (b = field)
    // b: 0=kind (0=section_hdr, 1=group_row, 2=child_row), 1=pid, 2=child_count, 3=expanded(0/1),
    //    4=icon_slot, 5=status_flags (1=efficiency, 2=suspended), 6=group_id,
    //    7=section_id (0=Apps, 1=Bg, 2=Win), 8=cpu_heat(0..4), 9=mem_heat(0..4),
    //    10=disk_heat(0..4), 11=net_heat(0..4), 12=gpu_heat(0..4)
    TM_I_PROC_ROW            = 200,

    // Details row a (b: 0=pid, 1=icon_slot, 2=status_code, 3=threads, 4=handles, 5=session, 6=priority)
    TM_I_DETAIL_ROW          = 210,

    // Services row a (b: 0=pid, 1=running(0=Stopped,1=Running,2=Paused,3=Pending))
    TM_I_SERVICE_ROW         = 220,

    // Startup row a (b: 0=enabled(0/1), 1=impact(0=NotMeasured,1=Low,2=Medium,3=High), 2=icon_slot, 3=orig_idx)
    TM_I_STARTUP_ROW         = 230,

    // Users row a (b: 0=kind(0=user,1=proc), 1=session_or_pid, 2=expanded, 3=proc_count, 4=icon_slot)
    TM_I_USER_ROW            = 240,

    // App history row a (b: 0=icon_slot, 1=cpu_heat, 2=net_heat)
    TM_I_HISTORY_ROW         = 250,

    // Perf header/misc flags
    TM_I_PERF_MEM_SLOTS_USED = 300,
    TM_I_PERF_MEM_SLOTS_TOT  = 301,
    TM_I_PERF_CPU_VIRT       = 302, // 0/1
    TM_I_PERF_DISK_IS_SYS    = 303, // a = disk idx
    TM_I_PERF_DISK_IS_PAGE   = 304, // a = disk idx
    TM_I_PERF_GPU_TEMP       = 305, // a = gpu idx (-1 if unavailable)
    TM_I_PERF_GPU_ENG_COUNT  = 306, // a = gpu idx
    TM_I_AFFINITY_MASK       = 310, // a = pid -> current process affinity mask
    TM_I_SYS_AFFINITY_MASK   = 311, // system affinity mask
    TM_I_PROC_PRIORITY       = 312, // a = pid -> 0=Realtime,1=High,2=AboveNormal,3=Normal,4=BelowNormal,5=Low
    TM_I_WAIT_CHAIN_COUNT    = 315, // last queried wait chain node count
    TM_I_WAIT_CHAIN_DEADLOCK = 316, // 0/1
    TM_I_PERF_GRID_OFFSET    = 320, // monotonically increasing tick count for scrolling graph gridlines
    TM_I_NET_IS_WIFI         = 321, // a = net idx -> 0=Ethernet, 1=Wi-Fi
    TM_I_NET_SIGNAL_BARS     = 322, // a = net idx -> 0..4
};

// ----------------------------------------------------------------------------
// Categories for tm_get_f64(cat, a, b)
// ----------------------------------------------------------------------------
enum {
    TM_F_CPU_TOTAL           = 1,   // 0..100
    TM_F_CPU_KERNEL          = 2,   // 0..100
    TM_F_CPU_GHZ             = 3,
    TM_F_CPU_BASE_GHZ        = 4,
    TM_F_MEM_PCT             = 10,  // 0..100
    TM_F_MEM_USED_GB         = 11,
    TM_F_MEM_TOTAL_GB        = 12,
    TM_F_MEM_AVAIL_GB        = 13,
    TM_F_DISK_TOTAL_PCT      = 20,  // 0..100 (for Processes header)
    TM_F_DISK_PCT            = 21,  // a = disk idx
    TM_F_DISK_READ_MBPS      = 22,  // a = disk idx
    TM_F_DISK_WRITE_MBPS     = 23,  // a = disk idx
    TM_F_DISK_RESP_MS        = 24,  // a = disk idx
    TM_F_DISK_XFER_SCALE     = 25,  // a = disk idx (MB/s or KB/s top of graph)
    TM_F_NET_TOTAL_PCT       = 30,  // 0..100
    TM_F_NET_SEND_KBPS       = 31,  // a = net idx
    TM_F_NET_RECV_KBPS       = 32,  // a = net idx
    TM_F_NET_SCALE_KBPS      = 33,  // a = net idx (top of graph)
    TM_F_GPU_TOTAL_PCT       = 40,  // 0..100
    TM_F_GPU_PCT             = 41,  // a = gpu idx
    TM_F_GPU_DED_USED_GB     = 42,  // a = gpu idx
    TM_F_GPU_DED_TOT_GB      = 43,  // a = gpu idx
    TM_F_GPU_SHR_USED_GB     = 44,  // a = gpu idx
    TM_F_GPU_SHR_TOT_GB      = 45,  // a = gpu idx
    TM_F_DPI_SCALE           = 50,  // e.g. 1.5
    TM_F_UPTIME_SEC          = 51,
};

// ----------------------------------------------------------------------------
// Categories for tm_get_str(cat, a, b, out, cap) -> bytes written
// ----------------------------------------------------------------------------
enum {
    // Global header / formatted totals
    TM_S_HDR_CPU             = 1,   // e.g. "7%"
    TM_S_HDR_MEM             = 2,   // e.g. "33%"
    TM_S_HDR_DISK            = 3,   // e.g. "0%"
    TM_S_HDR_NET             = 4,   // e.g. "0%"
    TM_S_HDR_GPU             = 5,   // e.g. "3%"
    TM_S_OS_VERSION          = 6,   // e.g. "Windows 11 Pro (Build 26200)"
    TM_S_LAST_MSG            = 7,   // dump file result / status banner
    TM_S_BROWSE_RESULT       = 8,   // last file chosen by GetOpenFileNameW
    TM_S_CPU_BRAND           = 9,   // e.g. "12th Gen Intel(R) Core(TM) i7-12800H"
    TM_S_MEM_HEADER_RIGHT    = 10,  // e.g. "32.0 GB DDR5"
    TM_S_MEM_TOP_SCALE       = 11,  // e.g. "31.7 GB"

    // Processes row a (b: 0=name, 1=status, 2=cpu, 3=mem, 4=disk, 5=net, 6=gpu, 7=gpu_engine, 8=exe_name, 9=cmdline, 10=publisher, 11=pid_str, 12=section_title)
    TM_S_PROC_ROW            = 100,

    // Details row a (b: 0=name, 1=pid, 2=status, 3=user, 4=cpu, 5=mem, 6=desc, 7=cmdline, 8=arch, 9=priority, 10=threads, 11=handles, 12=io_reads, 13=io_writes, 14=session, 15=cpu_time, 16=commit, 17=paged_pool, 18=np_pool, 19=path)
    TM_S_DETAIL_ROW          = 110,

    // Services row a (b: 0=name, 1=pid, 2=desc, 3=status, 4=group)
    TM_S_SERVICE_ROW         = 120,

    // Startup row a (b: 0=name, 1=publisher, 2=status, 3=impact, 4=type, 5=cmdline)
    TM_S_STARTUP_ROW         = 130,

    // Users row a (b: 0=name, 1=status, 2=cpu, 3=mem, 4=disk, 5=net, 6=gpu, 7=session_str, 8=client)
    TM_S_USER_ROW            = 140,

    // App history row a (b: 0=name, 1=cpu_time, 2=net, 3=metered, 4=tile, 5=downloads)
    TM_S_HISTORY_ROW         = 150,

    // Performance sidebar item: a = 0(CPU), 1(Mem), 2..17(Disk a-2), 18..33(Net a-18), 34..41(GPU a-34)
    // b: 0=title, 1=line1, 2=line2
    TM_S_PERF_SIDE           = 200,

    // Performance CPU values (a = 0..15):
    // 0=util("9%"), 1=speed("4.30 GHz"), 2=procs("214"), 3=threads("3842"), 4=handles("142310"), 5=uptime("1:04:22:18"),
    // 6=base_speed("2.40 GHz"), 7=sockets("1"), 8=cores("14"), 9=logical("20"), 10=virt("Enabled"),
    // 11=l1("1.2 MB"), 12=l2("11.5 MB"), 13=l3("24.0 MB"), 14=numa("1")
    TM_S_PERF_CPU            = 210,

    // Performance Memory values (a = 0..15):
    // 0=in_use("10.4 GB (412 MB)"), 1=avail("21.3 GB"), 2=committed("14/36 GB"), 3=cached("8.2 GB"),
    // 4=paged("540 MB"), 5=nonpaged("380 MB"), 6=speed("4800 MT/s"), 7=slots("2 of 2"),
    // 8=form_factor("SODIMM"), 9=hw_reserved("304 MB"), 10=comp_tooltip
    TM_S_PERF_MEM            = 220,

    // Performance Disk a values (b = 0..12):
    // 0=title("Disk 0 (C:)"), 1=model, 2=active_time("1%"), 3=avg_resp("0.4 ms"), 4=read_spd("0 KB/s"),
    // 5=write_spd("120 KB/s"), 6=capacity("954 GB"), 7=formatted("954 GB"), 8=sys_disk("Yes"),
    // 9=page_file("Yes"), 10=type("SSD (NVMe)"), 11=xfer_scale_str("100 KB/s")
    TM_S_PERF_DISK           = 230,

    // Performance Net a values (b = 0..12):
    // 0=title("Wi-Fi"), 1=adapter_name, 2=send("8.0 Kbps"), 3=recv("104 Kbps"), 4=scale_str("100 Kbps"),
    // 5=ssid, 6=conn_type("802.11ax"), 7=ipv4, 8=ipv6, 9=dns_suffix, 10=link_speed
    TM_S_PERF_NET            = 240,

    // Performance GPU a values (b = 0..16):
    // 0=title("GPU 0"), 1=name, 2=util("3%"), 3=ded_mem("0.4/8.0 GB"), 4=shr_mem("1.2/15.8 GB"),
    // 5=gpu_mem("1.6/23.8 GB"), 6=temp("42 °C"), 7=driver_ver, 8=driver_date, 9=dx_ver("12 (FL 12.1)"),
    // 10=location, 11=ded_scale("8.0 GB"), 12=shr_scale("15.8 GB"),
    // 13=eng0_name("3D"), 14=eng1_name("Copy"), 15=eng2_name("Video Decode"), 16=eng3_name("Video Processing")
    TM_S_PERF_GPU            = 250,

    // Wait chain line a
    TM_S_WAIT_CHAIN          = 260,
    // App history subtitle date
    TM_S_HISTORY_SINCE       = 261,
    // Startup last BIOS time
    TM_S_BIOS_TIME           = 262,
};

// ----------------------------------------------------------------------------
// Categories for tm_get_f32s(cat, a, b, out, cap) -> count written
// ----------------------------------------------------------------------------
enum {
    TM_H_CPU_TOTAL           = 1,   // 60 floats [0..100]
    TM_H_CPU_KERNEL          = 2,   // 60 floats [0..100]
    TM_H_CPU_CORE            = 3,   // a = core idx, 60 floats [0..100]
    TM_H_MEM                 = 4,   // 60 floats [0..100]
    TM_H_MEM_COMP            = 5,   // 4 floats: [in_use_frac, modified_frac, standby_frac, free_frac]
    TM_H_DISK_ACTIVE         = 6,   // a = disk idx, 60 floats [0..100]
    TM_H_DISK_READ           = 7,   // a = disk idx, 60 floats [0..100] normalized to scale
    TM_H_DISK_WRITE          = 8,   // a = disk idx, 60 floats [0..100] normalized to scale
    TM_H_NET_RECV            = 9,   // a = net idx, 60 floats [0..100] normalized to scale
    TM_H_NET_SEND            = 10,  // a = net idx, 60 floats [0..100] normalized to scale
    TM_H_GPU_UTIL            = 11,  // a = gpu idx, 60 floats [0..100]
    TM_H_GPU_ENG             = 12,  // a = gpu idx, b = eng (0..3), 60 floats [0..100]
    TM_H_GPU_DED             = 13,  // a = gpu idx, 60 floats [0..100]
    TM_H_GPU_SHR             = 14,  // a = gpu idx, 60 floats [0..100]
};

// ----------------------------------------------------------------------------
// Keys for tm_set_opt(key, val)
// ----------------------------------------------------------------------------
enum {
    TM_OPT_PROC_SORT_COL     = 1,   // 0=Name,1=Status,2=CPU,3=Mem,4=Disk,5=Net,6=GPU,7=GpuEng
    TM_OPT_PROC_SORT_ASC     = 2,   // 0/1
    TM_OPT_GROUP_BY_TYPE     = 3,   // 0/1
    TM_OPT_UPDATE_SPEED_MS   = 4,   // 500, 1000, 4000, 0(paused)
    TM_OPT_ALWAYS_ON_TOP     = 5,   // 0/1
    TM_OPT_DETAIL_SORT_COL   = 6,
    TM_OPT_DETAIL_SORT_ASC   = 7,
    TM_OPT_SVC_SORT_COL      = 8,
    TM_OPT_SVC_SORT_ASC      = 9,
    TM_OPT_STARTUP_SORT_COL  = 10,
    TM_OPT_STARTUP_SORT_ASC  = 11,
    TM_OPT_USER_SORT_COL     = 12,
    TM_OPT_USER_SORT_ASC     = 13,
    TM_OPT_HIST_SORT_COL     = 14,
    TM_OPT_HIST_SORT_ASC     = 15,
    TM_OPT_ACTIVE_TAB        = 16,
    TM_OPT_SEARCH_X          = 20,  // logical pt search box left for WM_NCHITTEST
    TM_OPT_SEARCH_W          = 21,  // logical pt search box width
    TM_OPT_SHOW_FULL_USER    = 22,
    TM_OPT_SHOW_ALL_HIST     = 23,
    TM_OPT_MINIMIZE_ON_USE   = 24,
    TM_OPT_HIDE_MINIMIZED    = 25,
    TM_OPT_SHOW_KERNEL_TIMES = 26,
    TM_OPT_SHOW_LOGICAL_CPU  = 27,
    TM_OPT_PROC_SHOW_VALUES  = 28,  // 0=values, 1=percents (legacy Memory alias)
    TM_OPT_DEFAULT_TAB       = 29,  // 0..7 persisted default start page
    TM_OPT_DETAIL_COL_MASK   = 30,  // persisted Details column bitmask
    TM_OPT_NAV_OPEN          = 31,  // persisted nav rail open state
    TM_OPT_SEARCH_VISIBLE    = 32,  // 0/1 search box rendered (0 on Performance)
    TM_OPT_MEM_VALUES        = 33,  // 1=values, 0=percents
    TM_OPT_DISK_VALUES       = 34,  // 1=values, 0=percents
    TM_OPT_FREEZE            = 35,  // 0/1 Ctrl-hold freeze
    TM_OPT_NET_VALUES        = 36,  // 1=values, 0=percents
    TM_OPT_TEXT_FOCUSED      = 37,  // 0/1 text field focused in Blood UI
    TM_OPT_SVC_HIGHLIGHT_PID = 38,  // 0 or PID whose services should be highlighted/filtered
    TM_OPT_PROC_COL_MASK     = 39,  // persisted Processes column bitmask (default 0x3F)
    TM_OPT_HIST_COL_MASK     = 40,  // persisted App history column bitmask (default 0x0F)
    TM_OPT_STARTUP_COL_MASK  = 41,  // persisted Startup column bitmask (default 0x0F)
    TM_OPT_USER_COL_MASK     = 42,  // persisted Users column bitmask (default 0x3F)
    TM_OPT_SVC_COL_MASK      = 43,  // persisted Services column bitmask (default 0x1F)
    TM_OPT_RESIZE_CURSOR     = 44,  // 0=arrow, 1=IDC_SIZEWE (column divider hover/drag)
};

// Keys for tm_set_str(key, s, len)
enum {
    TM_STR_SEARCH            = 1,
    TM_STR_COL_ORDER_PROC    = 2,   // "0,1,2,..."
    TM_STR_COL_ORDER_HIST    = 3,
    TM_STR_COL_ORDER_STARTUP = 4,
    TM_STR_COL_ORDER_USER    = 5,
    TM_STR_COL_ORDER_DETAIL  = 6,
    TM_STR_COL_ORDER_SVC     = 7,
};

// Actions for tm_action(act, a, b, text, len)
enum {
    TM_ACT_WIN_MIN           = 1,
    TM_ACT_WIN_MAX           = 2,
    TM_ACT_WIN_CLOSE         = 3,
    TM_ACT_TOGGLE_PROC_GRP   = 10,  // a = group_id
    TM_ACT_TOGGLE_USER       = 11,  // a = session_id
    TM_ACT_COLLAPSE_ALL_GRP  = 12,
    TM_ACT_EXPAND_ALL_GRP    = 13,
    TM_ACT_FORCE_REFRESH     = 14,
    TM_ACT_END_TASK          = 20,  // a = pid
    TM_ACT_END_TREE          = 21,  // a = pid
    TM_ACT_RESTART_PROC      = 22,  // a = pid
    TM_ACT_EFFICIENCY        = 23,  // a = pid, b = 0/1
    TM_ACT_PRIORITY          = 24,  // a = pid, b = 0..5
    TM_ACT_AFFINITY          = 25,  // a = pid, b = mask
    TM_ACT_SUSPEND           = 26,  // a = pid
    TM_ACT_RESUME            = 27,  // a = pid
    TM_ACT_OPEN_LOCATION     = 28,  // a = pid
    TM_ACT_PROPERTIES        = 29,  // a = pid
    TM_ACT_SEARCH_ONLINE     = 30,  // text = name
    TM_ACT_CREATE_DUMP       = 31,  // a = pid
    TM_ACT_WAIT_CHAIN        = 32,  // a = pid
    TM_ACT_RUN_NEW_TASK      = 40,  // a = admin(0/1), text = command
    TM_ACT_BROWSE_FILE       = 41,  // opens GetOpenFileNameW -> stored in TM_S_BROWSE_RESULT
    TM_ACT_SVC_START         = 50,  // text = service name
    TM_ACT_SVC_STOP          = 51,  // text = service name
    TM_ACT_SVC_RESTART       = 52,  // text = service name
    TM_ACT_OPEN_SERVICES_MSC = 53,
    TM_ACT_OPEN_RESMON       = 54,
    TM_ACT_STARTUP_TOGGLE    = 60,  // a = orig_idx
    TM_ACT_STARTUP_OPEN_LOC  = 61,  // a = orig_idx
    TM_ACT_HISTORY_DELETE    = 62,
    TM_ACT_USER_DISCONNECT   = 63,  // a = session_id
    TM_ACT_USER_LOGOFF       = 64,  // a = session_id
    TM_ACT_COPY_PERF         = 70,  // a = perf_sub
    TM_ACT_TOGGLE_EFF_GRP    = 71,  // a = group_id
    TM_ACT_END_GROUP         = 72,  // a = group_id
    TM_ACT_SWITCH_TO         = 73,  // a = pid (Win32 + UWP ApplicationFrameHost)
    TM_ACT_STARTUP_PROPS     = 74,  // a = orig_idx (ShellExecuteEx "properties")
    TM_ACT_MANAGE_USERS      = 75,  // opens ms-settings:otherusers / netplwiz
    TM_ACT_OPEN_PERFMON      = 76,  // opens perfmon.exe
    TM_ACT_OPEN_FEEDBACK     = 77,  // opens feedback-hub:
    TM_ACT_LIVE_KERNEL_DUMP  = 78,  // b = 0 full live dump, 1 kernel stacks/mini (async)
    TM_ACT_PROC_WIN_CMD      = 79,  // a = pid, b = 0 bring-to-front, 1 minimize, 2 maximize
    TM_ACT_USER_CONNECT      = 80,  // a = session_id
    TM_ACT_USER_SEND_MSG     = 81,  // a = session_id, text = "title|body" or "body"
    TM_ACT_SVC_PAUSE         = 82,  // text = service name
    TM_ACT_SVC_RESUME        = 83,  // text = service name
    TM_ACT_COPY_TEXT         = 84,  // text = UTF-8 text to copy to clipboard
    TM_ACT_ENSURE_SVCS_GOTO  = 85,  // a = pid -> ensure services loaded, return count
    TM_ACT_OPEN_WIN_SETTINGS = 86,  // opens ms-settings:
    TM_ACT_OPEN_HELP         = 87,  // opens Windows Task Manager help
};

// Exported C FFI functions (matched by `ffi.symbols: ["tm_*"]`)
uint64_t tm_init(uint64_t host, uint32_t w_pt, uint32_t h_pt);
void     tm_shutdown(void);
uint64_t tm_poll_gen(void);
uint64_t tm_snap_begin(void);
int64_t  tm_get_i64(uint32_t cat, uint32_t a, uint32_t b);
double   tm_get_f64(uint32_t cat, uint32_t a, uint32_t b);
uint64_t tm_get_str(uint32_t cat, uint32_t a, uint32_t b, uint8_t *out, uint64_t cap);
uint64_t tm_get_f32s(uint32_t cat, uint32_t a, uint32_t b, float *out, uint64_t cap);
uint64_t tm_get_icon(uint32_t slot, uint8_t *out, uint64_t cap);
void     tm_set_opt(uint32_t key, int64_t val);
void     tm_set_str(uint32_t key, const uint8_t *s, uint64_t len);
int64_t  tm_action(uint32_t act, uint64_t a, uint64_t b, const uint8_t *text, uint64_t len);

#ifdef __cplusplus
}
#endif