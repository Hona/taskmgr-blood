// Standalone synthetic telemetry test. Link with the other taskmgr C sources
// (not tm_sys.c) and the headless UI host from c_fuzz.c compiled with -Dwmain=fuzz_main.
// Never start the sampler or inspect live processes.
#include "../apps/taskmgr/c/tm_sys.c"
#include <assert.h>

static void group_limits(TmSnap *s) {
    s->seq++;
    s->proc_count = TM_MAX_PROCS;
    for (uint32_t i = 0; i < s->proc_count; i++) {
        TmProc *p = &s->procs[i];
        p->pid = 1000 + i;
        p->section_id = p->session_id = 1;
        p->mem_private = 1;
        snprintf(p->display, sizeof(p->display), "Worker %u", i);
    }
    rebuild_proc_view(s, &g_opt);
    assert(s->group_count == TM_MAX_PROCS);
    assert(s->proc_row_count == TM_MAX_PROCS);

    // One application can own more than 256 children. Sort the expanded group
    // by PID descending to exercise the full, non-power-of-two row count.
    s->seq++;
    for (uint32_t i = 0; i < s->proc_count; i++) strcpy(s->procs[i].display, "Worker");
    TmOpt opts = g_opt;
    opts.proc_sort_col = 8;
    opts.proc_sort_asc = 0;
    opts.expanded_grps[0] = proc_group_id(&s->procs[0]);
    rebuild_proc_view(s, &opts);
    assert(s->group_count == 1 && s->groups[0].count == TM_MAX_PROCS);
    assert(s->groups[0].mem_private == TM_MAX_PROCS);
    assert(s->proc_rows[0].child_count == TM_MAX_PROCS);
    assert(s->proc_row_count == TM_MAX_PROCS + 1);
    for (uint32_t i = 0; i < TM_MAX_PROCS; i++)
        assert(s->proc_rows[i + 1].pid == 1000 + TM_MAX_PROCS - 1 - i);
}

static void stable_tables(TmSnap *s) {
    TmOpt opts = {.hist_sort_col = 0, .hist_sort_asc = 1, .show_all_hist = 1};
    s->hist_total = 5;
    const char *names[] = {"Zulu", "Bravo", "bravo", "Alpha", "BRAVO"};
    for (int i = 0; i < 5; i++) strcpy(s->history[i].name, names[i]);
    rebuild_history_view(s, &opts);
    int expected[] = {3, 1, 2, 4, 0};
    for (int i = 0; i < 5; i++) assert(s->hist_rows[i] == expected[i]);
    opts.hist_sort_asc = 0;
    strcpy(opts.search, "bravo");
    rebuild_history_view(s, &opts);
    assert(s->hist_count == 3 && s->hist_rows[0] == 1 &&
           s->hist_rows[1] == 2 && s->hist_rows[2] == 4);
    s->hist_total = 0;
}

static void detail_names(TmSnap *s) {
    TmOpt opts = {.detail_sort_col = 0, .detail_sort_asc = 1};
    s->proc_count = 4;
    s->procs[0] = (TmProc){.pid = 41, .name = "WorkerB"};
    s->procs[1] = (TmProc){.pid = 33, .name = "worker"};
    s->procs[2] = (TmProc){.pid = 27, .name = "WORKERa"};
    s->procs[3] = (TmProc){.pid = 12, .name = "Worker"};
    // Equal folded names retain the ascending PID tie-break in both directions.
    const int expected[][4] = {{12, 33, 27, 41}, {41, 27, 12, 33}};
    for (int descending = 0; descending <= 1; ++descending) {
        opts.detail_sort_asc = !descending;
        rebuild_detail_view(s, &opts);
        assert(s->detail_count == 4);
        for (uint32_t i = 0; i < 4; ++i)
            assert(get_i64_locked(s, TM_I_DETAIL_ROW, i, 0) == expected[descending][i]);
    }
}

static void gpu_columns(TmSnap *s) {
    TmOpt opts = {.proc_col_mask = 63, .user_col_mask = 63};
    assert(!table_gpu_needed(&opts));
    opts.proc_col_mask |= 1u << 7;
    assert(table_gpu_needed(&opts));
    opts.active_tab = 4;
    assert(!table_gpu_needed(&opts));
    opts.user_col_mask |= 1u << 6;
    assert(table_gpu_needed(&opts));
    opts.active_tab = 5;
    assert(!table_gpu_needed(&opts));
    g_s.gpu_count = 1;
    g_s.gpu_defs[0].index = 3;
    PdhArr *engines = &g_s.pdh_arr[PD_GPU_UTIL];
    pdh_arr_push(engines, "pid_12_phys_0_eng_0_engtype_Copy", 12.0);
    pdh_arr_push(engines, "pid_8200_phys_0_eng_0_engtype_3D", 66.0);
    pdh_arr_push(engines, "pid_12_phys_0_eng_0_engtype_3D", 92.0);
    sample_gpus(s, false);
    TmProc p = {.pid = 12}, other = {.pid = 8200};
    attribute_gpu(&p);
    attribute_gpu(&other);
    assert(p.gpu_pct == 100.0 && !strcmp(p.gpu_engine, "GPU 3 - 3D"));
    assert(other.gpu_pct == 66.0 && s->gpu_total_pct == 100.0);
    engines->count = 0;
    sample_gpus(s, false);
    TmProc later = {.pid = 12};
    attribute_gpu(&later);
    assert(later.gpu_pct == 0.0 && !later.gpu_engine[0]);
    g_s.gpu_count = 0;
    pdh_arr_free(engines);
}

static void service_labels(void) {
    g_s.svc_count = 4;
    g_s.svc_all[0] = (TmService){.pid = 12, .status = 2, .desc = "Stopped"};
    g_s.svc_all[1] = (TmService){.pid = 12, .status = 1, .group = "Shared", .desc = "First"};
    g_s.svc_all[2] = (TmService){.pid = 12 + 4 * TM_MAX_SVCS, .status = 1, .desc = "Other"};
    g_s.svc_all[3] = (TmService){.pid = 12, .status = 1, .desc = "Second"};
    index_running_services_locked();
    TmProc p = {.pid = 12, .name = "SvcHost.EXE"};
    apply_service_label(&p);
    assert(strcmp(p.display, "Service Host: Shared") == 0 && p.icon_slot == TM_ICON_SERVICE);
    g_s.svc_count--;
    index_running_services_locked();
    apply_service_label(&p);
    assert(strcmp(p.display, "Service Host: First") == 0);
    p.pid = g_s.svc_all[2].pid;
    strcpy(p.name, "Other.exe");
    apply_service_label(&p);
    assert(strcmp(p.display, "Other") == 0);
}

static int64_t row(uint32_t i, uint32_t field) {
    return tm_get_i64_sys(TM_I_PROC_ROW, i, field);
}

static void publish_views(TmSnap *s) {
    s->seq++;
    s->proc_count = 5;
    s->procs[0] = (TmProc){.pid = 100, .name = "Editor.exe", .display = "Suite", .is_app = 1,
                           .session_id = 1, .cpu_pct = 1, .exe_path = "C:\\Tools\\Editor.exe"};
    s->procs[1] = (TmProc){.pid = 200, .name = "EDITOR.EXE", .display = "Suite", .is_app = 1,
                           .session_id = 1, .cpu_pct = 2, .win_title = "Open"};
    s->procs[2] = (TmProc){.pid = 300, .name = "Viewer.exe", .display = "Viewer", .cpu_pct = 5};
    s->procs[3] = (TmProc){.pid = 400, .name = "Memory Compression"};
    s->procs[4] = (TmProc){.pid = 0, .name = "Idle"};
    s->h_core[0][7] = 12.5f;
    rebuild_view(s, &g_opt);
    atomic_store(&g_ui_ptr, s);
    tm_snap_begin();
    uint64_t gid = (uint64_t)row(0, 6);
    assert(gid == 2635626863009508536ULL); // Existing a|1|editor.exe expansion key.
    assert(row(0, 1) == 200 && row(0, 2) == 2 && row(1, 1) == 300);

    tm_set_str(TM_STR_SEARCH, (const uint8_t *)" ToOlS\t", 7);
    assert(row(0, 1) == 200 && row(1, 1) == 300); // Still pinned to the unfiltered list.
    tm_snap_begin();
    assert(row(0, 1) == 100 && row(1, 1) == 0);
    tm_set_str(TM_STR_SEARCH, (const uint8_t *)"300", 3);
    tm_snap_begin();
    assert(row(0, 1) == 300 && row(1, 1) == 0);
    tm_set_str(TM_STR_SEARCH, NULL, 0);
    tm_set_opt_sys(TM_OPT_PROC_SORT_COL, 2);
    tm_set_opt_sys(TM_OPT_PROC_SORT_ASC, 0);
    tm_sys_action(TM_ACT_TOGGLE_PROC_GRP, gid, 0, NULL);
    tm_snap_begin();
    assert(row(0, 1) == 300 && row(1, 3) == 1);
    assert(row(2, 1) == 200 && row(3, 1) == 100);

    // Reapplying a settings block must not schedule any redraw, even with
    // equivalent booleans or an already-empty search.
    uint64_t stable = tm_poll_gen();
    tm_set_opt_sys(TM_OPT_PROC_SORT_COL, 2);
    tm_set_opt_sys(TM_OPT_PROC_SORT_ASC, 0);
    tm_set_opt_sys(TM_OPT_MEM_VALUES, 1);
    tm_set_opt_sys(TM_OPT_PROC_SHOW_VALUES, 0);
    tm_set_opt_sys(TM_OPT_DISK_VALUES, 42);
    tm_set_opt_sys(TM_OPT_NET_VALUES, 1);
    tm_set_str(TM_STR_SEARCH, NULL, 0);
    assert(tm_poll_gen() == stable);
    tm_set_opt_sys(TM_OPT_PROC_SHOW_VALUES, 1);
    assert(tm_poll_gen() != stable && !atomic_load(&g_mem_values));
    stable = tm_poll_gen();
    tm_set_opt_sys(TM_OPT_MEM_VALUES, 0);
    assert(tm_poll_gen() == stable);
    tm_set_opt_sys(TM_OPT_MEM_VALUES, 1);
    assert(tm_poll_gen() != stable && atomic_load(&g_mem_values));
    tm_set_str(TM_STR_SEARCH, (const uint8_t *)"300", 3);
    stable = tm_poll_gen();
    tm_set_str(TM_STR_SEARCH, (const uint8_t *)"300\0other", 9);
    assert(tm_poll_gen() == stable);
    tm_set_str(TM_STR_SEARCH, NULL, 0);

    // Secondary tables can change without a new process sample, even while paused.
    tm_set_opt_sys(TM_OPT_ACTIVE_TAB, 5);
    g_s.hist_count = 1;
    strcpy(g_s.hist[0].name, "History");
    secondary_tick_paused(true);
    tm_snap_begin();
    assert(row(3, 1) == 100 && tm_get_i64_sys(TM_I_DETAIL_COUNT, 0, 0) == 5);
    tm_set_opt_sys(TM_OPT_ACTIVE_TAB, 0);
    tm_snap_begin();
    assert(tls_snap->hist_total == 1 && strcmp(tls_snap->history[0].name, "History") == 0);
    assert(tls_snap->h_core[0][7] == 12.5f && row(3, 1) == 100);

    // A fresh sample must invalidate the previous aggregation for the same query.
    g_back->seq = tls_snap->seq + 1;
    g_back->proc_count = 1;
    g_back->procs[0] = (TmProc){.pid = 500, .name = "Other.exe"};
    rebuild_view(g_back, &g_opt);
    AcquireSRWLockExclusive(&g_lock);
    publish_sampler_ready_locked(g_back);
    ReleaseSRWLockExclusive(&g_lock);
    tm_set_opt_sys(TM_OPT_PROC_SORT_ASC, 1);
    assert(row(3, 1) == 100);
    tm_snap_begin();
    assert(row(0, 1) == 500 && row(1, 1) == 0);
}

static void visible_apps(void) {
    TmProc procs[] = {
        {.session_id=1, .name="Editor.exe", .is_app=1, .exe_path="C:/Tools/Editor.exe"},
        {.session_id=1, .name="editor.exe", .exe_path="c:/tools/editor.exe"},
        {.session_id=2, .name="editor.exe", .exe_path="C:/Tools/Editor.exe"},
        {.session_id=1, .name="Editor.exe", .exe_path="C:/Other/Editor.exe"},
        {.session_id=1, .name="Explorer.exe", .is_app=1},
        {.session_id=1, .name="explorer.exe"},
        {.session_id=1, .name="tool.exe", .is_app=1},
        {.session_id=1, .name="tool.exe"},
    };
    // Same leading 159 bytes is not the same executable.
    memset(procs[6].exe_path, 'a', 180);
    memset(procs[7].exe_path, 'a', 180);
    strcpy(procs[6].exe_path + 180, "/Tool.exe");
    strcpy(procs[7].exe_path + 180, "/Other/Tool.exe");
    classify_processes(procs, sizeof(procs) / sizeof(*procs));
    assert(procs[1].is_app && procs[1].section_id == 0);
    assert(!procs[2].is_app && !procs[3].is_app && !procs[5].is_app && !procs[7].is_app);
}

static void process_lifetimes(TmSnap *s) {
    // Equal low PID bits must not evict a different live process's counters.
    for (uint32_t epoch = 1; epoch <= 3; epoch++) {
        for (uint32_t i = 1; i <= TM_MAX_PROCS; i++) {
            bool fresh;
            PrevProc *p = prev_get(i * 1024, i == 7 && epoch >= 2 ? 2 : 1, epoch, &fresh);
            assert(fresh == (epoch == 1 || (epoch == 2 && i == 7)));
            assert(p->cpu_100ns == (fresh ? 0 : i));
            p->cpu_100ns = i;
            p->last_epoch = epoch;
        }
    }
    s->proc_count = 3;
    s->procs[0] = (TmProc){.pid=4, .name="Alpha.exe"};
    s->procs[1] = (TmProc){.pid=8, .name="Beta.exe"};
    s->procs[2] = (TmProc){.pid=12, .name="Gamma.exe"};
    strcpy(g_s.current_user, "Demo");
    double seconds[] = {0.25, 0.0, 86400.0};
    history_update(s, seconds);
    history_update(s, seconds);
    assert(g_s.hist_count == 1 && g_s.hist[0].cpu_secs == 0.5);
    history_reset();
    assert(g_s.hist[0].cpu_secs == 0.0);
    g_s.hist_count = 0;
}

int main(void) {
    opt_defaults(&g_opt);
    g_opt.group_by_type = 0;
    TmSnap *s = snap_new_locked();
    g_back = snap_new_locked();
    g_snap_c = snap_new_locked();
    assert(s && g_back && g_snap_c);
    group_limits(s);
    stable_tables(s);
    detail_names(s);
    gpu_columns(s);
    service_labels();
    visible_apps();
    process_lifetimes(s);
    publish_views(s);
    tm_sys_stop();
    puts("PASS: synthetic process views");
    return 0;
}
