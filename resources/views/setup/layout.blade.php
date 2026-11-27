<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Dispatch connector · setup</title>
<style>
  :root { --navy: #0e2433; --signal: #f6be00; --ink: #111a21; --mist: #f3f5f7; --line: #e2e8f0; --muted: #64748b; --good: #17895e; --bad: #d64236; --warn: #8a6400; }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--mist); color: var(--navy); font: 15px/1.5 ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
  a { color: inherit; }
  .shell { max-width: 1240px; margin: 32px auto; padding: 0 20px; }
  .frame { display: flex; overflow: hidden; border-radius: 18px; background: #fff; box-shadow: 0 30px 60px -34px rgb(14 36 51 / .45), 0 0 0 1px var(--line); }
  .bar { display: flex; align-items: center; justify-content: space-between; margin-bottom: 14px; }
  .bar b { font-size: 18px; font-weight: 900; } .bar small { color: var(--muted); }
  aside { flex: 0 0 280px; padding: 18px; border-right: 1px solid var(--line); background: #fbfcfd; display: flex; flex-direction: column; gap: 4px; }
  .st { display: flex; align-items: center; gap: 12px; padding: 10px 12px; border-radius: 12px; text-decoration: none; }
  .st.is-cur { background: #fff; box-shadow: 0 1px 2px rgb(0 0 0 / .06), 0 0 0 1px var(--line); }
  .st.is-locked { opacity: .5; pointer-events: none; }
  .dot { flex: 0 0 28px; height: 28px; border-radius: 50%; display: grid; place-items: center; font-size: 12.5px; font-weight: 900; background: #e2e8f0; color: var(--muted); }
  .is-done .dot { background: var(--good); color: #fff; } .is-cur .dot { background: var(--signal); color: var(--ink); }
  .st b { display: block; font-size: 14px; } .st small { display: block; font-size: 12px; color: var(--muted); }
  main { flex: 1; min-width: 0; padding: 32px 36px; display: flex; flex-direction: column; gap: 20px; min-height: 640px; }
  .kicker { font-size: 12.5px; font-weight: 700; color: var(--muted); } h1 { margin: 2px 0 4px; font-size: 26px; font-weight: 900; letter-spacing: -.01em; } .lead { margin: 0; color: var(--muted); max-width: 70ch; }
  .grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 16px; max-width: 780px; }
  label { display: flex; flex-direction: column; gap: 6px; } label span { font-size: 13px; font-weight: 700; } label small, .help { font-size: 12.5px; color: var(--muted); }
  input, select { width: 100%; padding: 11px 13px; border-radius: 11px; border: 0; box-shadow: inset 0 0 0 1px #cbd5e1; font: inherit; background: #fff; color: var(--navy); }
  input:focus-visible, select:focus-visible, button:focus-visible, a:focus-visible { outline: 3px solid var(--signal); outline-offset: 2px; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  .btn { display: inline-flex; align-items: center; gap: 8px; height: 44px; padding: 0 20px; border: 0; border-radius: 12px; font: inherit; font-weight: 800; font-size: 14px; cursor: pointer; text-decoration: none; white-space: nowrap; flex-shrink: 0; }
  .btn-go { background: var(--signal); color: var(--ink); } .btn-dark { background: var(--navy); color: #fff; } .btn-plain { background: #fff; box-shadow: inset 0 0 0 1px #cbd5e1; color: var(--navy); }
  .btn[disabled] { background: #e2e8f0; color: #94a3b8; cursor: not-allowed; }
  .foot { margin-top: auto; display: flex; align-items: center; gap: 12px; border-top: 1px solid #f1f5f9; padding-top: 20px; } .foot .right { margin-left: auto; }
  .note { padding: 12px 16px; border-radius: 12px; font-size: 13.5px; max-width: 880px; }
  .note.good { background: rgb(23 137 94 / .08); color: #0f6e4a; box-shadow: inset 0 0 0 1px rgb(23 137 94 / .2); }
  .note.bad { background: rgb(214 66 54 / .08); color: #a5281f; box-shadow: inset 0 0 0 1px rgb(214 66 54 / .3); }
  .note.warn { background: #fff6d6; color: var(--warn); box-shadow: inset 0 0 0 1px rgb(246 190 0 / .4); }
  .note.plain { background: #f6f8fa; color: #475569; box-shadow: inset 0 0 0 1px var(--line); }
  .checks { display: flex; flex-direction: column; gap: 6px; max-width: 880px; }
  .check { display: flex; align-items: center; gap: 12px; padding: 11px 16px; border-radius: 12px; font-size: 14px; }
  .check.ok { background: rgb(23 137 94 / .06); box-shadow: inset 0 0 0 1px rgb(23 137 94 / .2); } .check.no { background: rgb(214 66 54 / .07); color: #a5281f; box-shadow: inset 0 0 0 1px rgb(214 66 54 / .3); } .check.soft { background: #fff6d6; color: var(--warn); box-shadow: inset 0 0 0 1px rgb(246 190 0 / .35); }
  .check b { width: 18px; text-align: center; } .check span { flex: 1; } .check small { opacity: .8; font-size: 12.5px; }
  pre { margin: 0; padding: 14px 16px; border-radius: 12px; background: #0b1620; color: #d9e4ea; font: 12.5px/1.6 ui-monospace, SFMono-Regular, Menlo, monospace; white-space: pre-wrap; }
  details { max-width: 880px; } summary { cursor: pointer; font-weight: 700; padding: 6px 0; }
  .pick { display: flex; flex-direction: column; gap: 6px; padding: 10px; border-radius: 12px; box-shadow: inset 0 0 0 1px #cbd5e1; max-width: 880px; }
  .opt { display: flex; flex-direction: row; align-items: center; gap: 10px; padding: 9px 12px; border-radius: 10px; cursor: pointer; font-size: 14px; }
  .search { display: flex; gap: 8px; }
  .opt:has(input:checked) { background: #e8f1fb; } .opt input { width: auto; box-shadow: none; } .opt small { margin-left: auto; color: #94a3b8; }
  .cards { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 12px; max-width: 880px; }
  .card { display: flex; flex-direction: row; align-items: flex-start; gap: 10px; padding: 14px 16px; border-radius: 12px; cursor: pointer; box-shadow: inset 0 0 0 2px var(--line); }
  .card:has(input:checked) { background: #e8f1fb; box-shadow: inset 0 0 0 2px var(--navy); } .card input { width: auto; box-shadow: none; margin-top: 3px; }
  .card b { display: block; font-size: 14.5px; } .card small { color: var(--muted); font-size: 12.5px; }
  .pair { display: grid; grid-template-columns: 1.1fr 1fr; gap: 18px; max-width: 1000px; }
  .dark { display: flex; flex-direction: column; gap: 14px; padding: 24px; border-radius: 16px; background: var(--navy); color: #fff; }
  .dark > span { display: flex; flex-direction: column; gap: 6px; }
  .dark small { color: #93a7b4; font-size: 12px; } .dark .y { color: var(--signal); font-weight: 700; font-size: 12.5px; }
  .copyrow { display: flex; align-items: center; justify-content: space-between; gap: 8px; padding: 8px 12px; border-radius: 10px; background: rgb(255 255 255 / .1); font: 14px ui-monospace, Menlo, monospace; word-break: break-all; }
  .copy { flex-shrink: 0; border: 0; border-radius: 6px; padding: 3px 8px; background: rgb(255 255 255 / .16); color: #fff; font-weight: 700; font-size: 11.5px; cursor: pointer; }
  .code { display: block; font: 900 44px/1 ui-monospace, Menlo, monospace; letter-spacing: .14em; color: var(--signal); }
  .wait { display: flex; flex-direction: column; gap: 10px; padding: 24px; border-radius: 16px; background: #f6f8fa; box-shadow: inset 0 0 0 1px var(--line); }
  .wait.ok { background: rgb(23 137 94 / .08); box-shadow: inset 0 0 0 1px rgb(23 137 94 / .3); } .wait b { font-size: 18px; }
  @media (max-width: 860px) { .frame { flex-direction: column; } aside { flex-basis: auto; flex-direction: row; overflow-x: auto; } .st small { display: none; } .grid, .cards, .pair { grid-template-columns: 1fr; } main { padding: 24px 20px; } }
  @media (prefers-reduced-motion: reduce) { * { transition: none !important; } }
</style>
</head>
<body>
<div class="shell">
  <div class="bar"><b>Dispatch connector · setup</b><small>{{ request()->getHost() }}</small></div>
  @yield('body')
</div>
</body>
</html>
