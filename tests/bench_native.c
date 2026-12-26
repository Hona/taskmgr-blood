// Compile this same workload against both sampler trees. No service, device,
// process or metadata enumeration; timings exclude the identity checks.
#include "tm_sys.c"
#include <assert.h>
#include <stdio.h>

enum { ROWS = 384, HISTORY = 256, REPEATS = 16, TRIALS = 5 };
enum Work { DETAILS, ORDERED, SERVICES, HISTORY_VIEW, PROCESSES, GPU, WORK_COUNT };
static const char *names[] = {"details", "ordered_details", "services", "history", "processes", "gpu"};
static volatile unsigned sink;

static void exercise(TmSnap *snap, TmOpt *opt, enum Work mode) {
    switch (mode) {
        case DETAILS: case ORDERED:
            rebuild_detail_view(snap, opt);
            sink += snap->detail_count;
            break;
        case SERVICES:
            rebuild_service_view(snap, opt);
            sink += snap->svc_count;
            break;
        case HISTORY_VIEW:
            rebuild_history_view(snap, opt);
            sink += snap->hist_count;
            break;
        case PROCESSES:
            ++snap->seq;
            rebuild_proc_view(snap, opt);
            sink += snap->group_count;
            break;
        case GPU:
#ifdef BASELINE
            sample_gpus(snap);
#else
            sample_gpus(snap, true);
#endif
            sink += g_s.proc_gpu_count;
            break;
        default: abort();
    }
}

// Verify the complete row order, not just the first entry or row count.
static void check_results(TmSnap *s, enum Work mode) {
    if (mode == PROCESSES) {
        assert(s->group_count == ROWS && s->proc_row_count == ROWS + 3);
        for (unsigned i = 0; i < ROWS; ++i) {
            const TmProcRow *row = &s->proc_rows[i + 2]; // apps and background headings
            assert(row->kind == 1 && row->pid >= 100 && (row->pid - 100) % 4 == 0);
            unsigned index = (row->pid - 100) / 4;
            assert(index < ROWS && (index * 293) % ROWS == i);
        }
    } else if (mode == GPU) {
        assert(g_s.proc_gpu_count == ROWS);
        for (unsigned i = 0; i < ROWS; ++i) {
            uint32_t pid = 100 + 4*i;
#ifdef BASELINE
            TmProcGpu *pg = &g_s.proc_gpu[i];
#else
            TmProcGpu *pg = gpu_slot(pid);
#endif
            assert(pg->pid == pid && pg->pct > 0.599 && pg->pct < 0.601);
        }
    } else {
        unsigned count = mode == SERVICES ? s->svc_count : mode == HISTORY_VIEW ? s->hist_count : s->detail_count;
        assert(count == (mode == HISTORY_VIEW ? HISTORY : ROWS));
        for (unsigned i = 0; i < count; ++i) {
#ifdef BASELINE
            unsigned index = mode == SERVICES ? s->svc_rows[i].idx : mode == HISTORY_VIEW ? s->hist_rows[i].idx : s->detail_rows[i].proc_idx;
#else
            unsigned index = mode == SERVICES ? s->svc_rows[i] : mode == HISTORY_VIEW ? s->hist_rows[i] : s->detail_rows[i];
#endif
            unsigned stride = mode == SERVICES ? 211 : mode == HISTORY_VIEW ? 229 : mode == ORDERED ? 1 : 293;
            assert(index < count && (index * stride) % count == i);
        }
    }
}

int main(void) {
    DWORD_PTR mask, system;
    if (!GetProcessAffinityMask(GetCurrentProcess(), &mask, &system)) return 1;
    DWORD_PTR core = (mask & 4) ? 4 : (mask & -mask);
    if (!SetThreadAffinityMask(GetCurrentThread(), core)) return 1;
    printf("affinity_mask %llu\n", (unsigned long long)core);
    LARGE_INTEGER freq, start, end;
    QueryPerformanceFrequency(&freq);
    TmOpt opt;
    opt_defaults(&opt);
    opt.hist_sort_col = 0;
    opt.detail_sort_asc = opt.svc_sort_asc = opt.hist_sort_asc = opt.proc_sort_asc = 1;
    TmSnap *snap = calloc(1, sizeof(*snap));
    assert(snap);
    snap->seq = 1;
    snap->proc_count = g_s.svc_count = ROWS;
    snap->hist_total = HISTORY;
    g_s.gpu_count = 1;
    g_s.gpu_defs[0].index = 0;
    for (unsigned i = 0; i < ROWS; ++i) {
        TmProc *p = &snap->procs[i];
        p->pid = 100 + 4*i;
        p->section_id = p->session_id = 1;
        snprintf(p->name, sizeof(p->name), "mock-%03u.exe", (i*293)%ROWS);
        strcpy(p->display, p->name);
        snprintf(g_s.svc_all[i].name, sizeof(g_s.svc_all[i].name), "service-%03u", (i*211)%ROWS);
        if (i < HISTORY) {
            snprintf(snap->history[i].name, sizeof(snap->history[i].name), "History %03u", (i*229)%HISTORY);
            snap->history[i].is_uwp = 1;
        }
    }
    for (unsigned i = 0; i < 3*ROWS; ++i) {
        char name[80];
        snprintf(name, sizeof(name), "pid_%u_phys_0_eng_0_engtype_3D", 100 + 4*(i%ROWS));
        pdh_arr_push(&g_s.pdh_arr[PD_GPU_UTIL], name, 0.2);
    }
    printf("snapshot_bytes %zu\n", sizeof(*snap));
    for (enum Work mode = DETAILS; mode < WORK_COUNT; ++mode) {
        if (mode == ORDERED) {
            for (unsigned i = 0; i < ROWS; ++i)
                snprintf(snap->procs[i].name, sizeof(snap->procs[i].name), "mock-%03u.exe", i);
        }
        exercise(snap, &opt, mode);
        check_results(snap, mode);
        printf("%s", names[mode]);
        for (int trial = 0; trial < TRIALS; ++trial) {
            QueryPerformanceCounter(&start);
            for (int k = 0; k < REPEATS; ++k) exercise(snap, &opt, mode);
            QueryPerformanceCounter(&end);
            printf(" %.3f", (end.QuadPart-start.QuadPart)*1e6/freq.QuadPart/REPEATS);
        }
        check_results(snap, mode);
        puts("");
    }
    pdh_arr_free(&g_s.pdh_arr[PD_GPU_UTIL]);
    free(snap);
    return 0;
}
