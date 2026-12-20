# Blood v0.0.12 + `pkg/ui` ("blood rune") Quick Reference

Verified against `anomalyco/blood` `v0.0.12` on Windows (`blade`).

## Language Rules (CRITICAL — avoid compile errors!)
- **Namespace**: every file in `apps/taskmgr/` starts with `namespace taskmgr`. All items in the same package share the namespace — **no imports needed** between files in `apps/taskmgr/`, and do NOT duplicate `pub` names across files. Use `priv fn` for file-private helpers (or unique prefixes).
- **Clone is automatic**: NEVER write `@derive(std.Clone)` or `@derive(Clone)`. Use `@derive(Copy)` or `@derive(Copy, Eq)` on small value structs/enums.
- **No `from {}` on `impl` methods**: write `fn on(mut s: App, msg: Msg) -> ui.Cmd<Msg> { ... }` (NOT `from {}`). `impl ui.App<Msg>` methods (`draw` and `on`) are **pure** (cannot call `TmHost`).
- **No `let mut`**: write `let x: u64 = 0u64`, then `x += 1u64`.
- **No `+` on strings**: use interpolation `"${a}${b}"` or `let s: str = ""; s.push("hi")`. Literal `$` is `$$`.
- **Unicode escapes**: `"\u{E713}"` works in string literals.
- **Typed numeric literals**: when inference might be ambiguous, suffix with `u8`, `u32`, `u64`, `i32`, `i64`, `f32`, `f64`. Conversions: `.to_u64()`, `.to_u32()`, `.to_i64()`, `.to_f32()`, `.to_f64()`.
- **String length**: `s.len` (or `s.len()`). `Vec<T>` length: `v.len()`. `Vec.new<T>()`, `Vec.with_capacity<T>(n)`, `v.push(x)`, `v[i]`.
- **Array literals & slicing**: `[0.0f32; 60]` or `let a: [f32; 4] = [0.0, 0.0, 0.0, 0.0]`. `mut [T; N]` coerces to `mut [T]`. `str` auto-borrows to `[u8]`.
- **Closures**: `|mut v| { ... }`. In `v.row(...)`, `v.col(...)`, `v.stack(...)`, `v.scroll(...)`, the closure takes `mut v` (no return value).
- **Loops**: `for i in 0u64..n { ... }`, `while cond { ... }`, `break`, `continue`.
- **Option**: `.Some(x)` / `.None` (or `Option.Some(x)` / `Option.None`). Check with `match opt { .Some(x) => ..., .None => ... }` or `if opt is .Some(x) { ... }`.
- **Semicolons**: optional (newline-delimited). Commas in struct/enum literals and call args are standard (optional before newline).
- **Implicit return**: last expression in block without `;` returns. Early return: `return` (for unit) or `return val`.
- **Enum variant matching**: `match s.tab { Tab.Processes => ..., _ => ... }`. Pattern test: `if s.tab is Tab.Processes { ... }`.

## `pkg/ui` Core API
- **Colors** (linear sRGB inside, convert from hex with `Color.from_rgb`):
  - `ui.Color.from_rgb(0x191919u32, 1.0)`
  - `ui.Color.srgb(25u8, 25u8, 25u8, 1.0)`
  - `ui.Color.clear()` (transparent — lets real DWM Mica show through!)
- **Sizing**: `ui.Sizing.Fixed { pt: 32.0 }`, `ui.Sizing.Fill`, `ui.Sizing.Hug` (or `.Fixed { pt: 32.0 }`, `.Fill`, `.Hug`).
- **Align**: `ui.Align.Start`, `.Center`, `.End`, `.Baseline`.
- **Insets**: `ui.Insets.zero()`, `ui.Insets.all(8.0)`, `ui.Insets.xy(12.0, 4.0)`, `ui.Insets { left: 8.0, top: 4.0, right: 8.0, bottom: 4.0 }`.
- **CornerRadii**: `ui.CornerRadii.new(tl, tr, br, bl)` (e.g. `ui.CornerRadii.new(8.0, 0.0, 0.0, 0.0)`).
- **Font**:
  - `ui.FACE_REGULAR` (0, weight 400), `ui.FACE_MEDIUM` (1, 500), `ui.FACE_SEMIBOLD` (2, 600), `ui.FACE_BOLD` (3, 700), `ui.FACE_MONO` (4), `ui.FACE_LIGHT` (5), `ui.FACE_TABULAR_MONO` (6), `ui.FACE_USER` (16 — registered to `"Segoe Fluent Icons"`!).
  - `ui.Font.sized(12.0, ui.FACE_REGULAR)`
  - `ui.Font.aligned(12.0, ui.FACE_REGULAR, ui.TextAlign.Right)` (`TextAlign.Left`, `.Center`, `.Right`).
- **Box** (container descriptor; all fields have defaults):
  ```blood
  ui.Box {
      w: .Fill, h: .Fixed { pt: 32.0 },
      pad: ui.Insets.xy(8.0, 0.0),
      bg: col,
      border_color: bcol, border_w: 1.0,
      gap: 6.0, radius: 4.0, opacity: 1.0,
      align: .Center, clip: true,
  }
  ```
- **Style** (applied to the *immediately preceding* node via `v.style(ui.Style { ... })`!):
  - NOTE: for `v.row`/`v.col`/`v.stack`, call `v.style(...)` **inside** the closure or after? **After** the leaf (`v.text_box(...)` then `v.style(...)`), or **first thing after `v.open_*`** / **after `v.end`** — `v.style` edits `v.decl.id.len() - 1` (the most recently pushed node!).
  - For a container, either pass `bg`/`border_color`/`border_w`/`radius`/`clip` directly in `ui.Box { ... }`, OR use `let g = v.open_col(key, box); v.style(ui.Style { ... }); ... children ...; v.end(move g)`! (So for per-corner `radii`, `overlay: true`, `shadow_blur`, `ink_color`, etc., `open_*` -> `v.style(...)` -> children -> `v.end(move g)` ALWAYS targets the container itself!)
  - Fields on `ui.Style`: `pad`, `radius`, `radii: Option<ui.CornerRadii>`, `border_w`, `fill_color: Option<ui.Color>`, `border_color: Option<ui.Color>`, `ink_color: Option<ui.Color>`, `text_align: Option<ui.TextAlign>`, `text_trim: ui.TextTrim` (`.None` or `.Cap`), `shadow_blur`, `shadow_dy`, `shadow_alpha`, `opacity`, `clip_children: bool`, `overlay: bool`, `blocks_input: bool`.
- **Containers**:
  - `v.row(key, box, |mut v| { ... })`, `v.col(key, box, |mut v| { ... })`, `v.stack(key, box, |mut v| { ... })`, `v.scroll(key, box, |mut v| { ... })`
  - `v.row_ix(ix, box, |mut v| { ... })`, `v.col_ix(ix, box, |mut v| { ... })`
  - `let g = v.open_col(key, box); v.style(...); ...; v.end(move g)` (also `open_row`, `open_stack`, `open_scroll`, `open_row_ix`, `open_col_ix`)
  - **Every sibling key inside the same container MUST be unique!** Use `ix` (`row_ix`) or `"row_${i}"`.
- **Leaves**:
  - `v.text_in(key, "hello", font)` then `v.style(ui.Style { ink_color: .Some(col) })`
  - `v.text_box(key, "hello", w, h, font)` then `v.style(ui.Style { ink_color: .Some(col), clip_children: true })`
  - `v.button_box(key, "", .Fill, .Fill, font, Msg.Foo)` — transparent full-box hit target (put on top inside `v.stack` for clickable rows/cards/nav items!).
  - `v.spacer(key, w, h)` — spacer (`.Fill` pushes siblings apart!).
  - `v.image(key, ui.Size { w: 16.0, h: 16.0 }, img_id)` — uploaded RGBA image.
  - `v.field_in(key, placeholder, w, h, font, s.search, on_search_change)` — where `on_search_change` is a top-level `fn on_search_change(move ch: ui.FieldChange) -> Msg { Msg.SearchChange { ch } }`.
  - `v.canvas(key, ui.Size { w, h }, state, paint_fn)` — where `paint_fn: fn(S, mut ui.canvas.Ctx) -> ui.canvas.Ctx`.
    - Inside `paint_fn`:
      - `c.line(ui.canvas.Pt.new(x0, y0), ui.canvas.Pt.new(x1, y1), ui.canvas.StrokeStyle { width: 1.2, ink: col, dash_period: 0.0, dash_duty: 1.0 })`
      - `c.tri(Pt.new(ax, ay), Pt.new(bx, by), Pt.new(cx, cy), ink, ink, ink, 0u32)`
      - Limit per canvas: **256 strokes, 128 triangles** (60-sample graph = 59*2 = 118 tris + 59 strokes -> fits easily!).
      - Return `c`.
- **Commands**: `ui.Cmd.none<Msg>()`, `ui.Cmd.send(msg)`, `ui.Cmd.One { effect: ui.Effect.Quit }`, `ui.Cmd.One { effect: ui.Effect.Focus { key } }`.

## Build & Verify
Edit files in `C:\Users\Lukem\code\taskmgr-blood\apps\taskmgr\`.
Do NOT run `blood build` locally on `adais` — the orchestrator syncs and builds on `blade` via `sync_and_build.ps1`.