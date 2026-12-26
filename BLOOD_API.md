# Blood 0.0.23 and Task Manager

Use [the tagged source](https://github.com/anomalyco/blood/tree/v0.0.23), its [Blood skill](https://github.com/anomalyco/blood/blob/v0.0.23/skills/blood/SKILL.md), and `blood guide ui`. Build and test commands are in [README](README.md#build-on-windows).

## Workspace

- `apps/taskmgr` is the `taskmgr` package. The local dependency graph uses `ui` and `ui.tokens`. The source folders for the split packages are nested under `pkg/ui/`.
- Edit `pkg_ui_sw/`, not generated files under `pkg/`. Keep upstream `win/ui_win.h` and `win/uia_win.c` intact. Software host declarations live in `sw_win.h`.
- The bridge is `apps/taskmgr/ffi.blood` and `apps/taskmgr/c/tm_abi.h`. Use fixed arrays for bounded output. A `str` borrows directly as a read-only `[u8]`; do not allocate an intermediate buffer. Return `view str` for borrowed text and own the data only when it must outlive its source.

## UI

- `App.on` receives `mut cmds: ui.Cmds<Msg>`; use `cmds.quit()` to exit. `App.draw` reads state. Host operations belong in the event loop, not in drawing callbacks.
- Set layout on `ui.Box`. Pass `style: v.style(ui.Style { ... })` at creation. Set `bg`, `color`, `font` and `clip_children` on the style, not the box. Use `v.rect` for a leaf, and `v.on_click` in the container that owns the action.
- `v.text_field` takes a `ui.FieldSpec` and a change callback. Keep focus IDs synchronized with the full parent key path. `v.canvas_static` accepts a painter with a borrowed mutable canvas context.
- `table_columns` produces display IDs and widths shared by headers, hit testing, and visible rows. Native string field numbers are not the same as display IDs. `page_rows` counts fully visible rows; one more may be drawn, clipped at the edge.