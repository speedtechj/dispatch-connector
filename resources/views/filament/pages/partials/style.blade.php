{{-- Small styles for the connector pages (no build step needed). --}}
<style>
    .dc { --navy: #0e2433; --muted: #64748b; --line: #e2e8f0; --soft: #f6f8fa; --good: #17895e; --bad: #d64236; --warn: #8a6400;
          display: flex; flex-direction: column; gap: 1rem; color: var(--navy); }
    .dark .dc { --navy: #e6edf2; --muted: #94a3b8; --line: rgb(255 255 255 / .1); --soft: rgb(255 255 255 / .04); }
    .dc-grid { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: .75rem; }
    @media (max-width: 900px) { .dc-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); } }
    @media (max-width: 560px) { .dc-grid { grid-template-columns: 1fr; } }
    .dc-card { display: flex; flex-direction: column; gap: .25rem; padding: 1rem; border-radius: .75rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-card small { font-size: 12px; color: var(--muted); }
    .dc-card b { font-size: 17px; font-weight: 700; }
    .dc-card b.is-good { color: var(--good); } .dc-card b.is-bad { color: var(--bad); } .dc-card b.is-warn { color: var(--warn); }
    .dc-note { padding: .75rem 1rem; border-radius: .75rem; font-size: 13.5px; }
    .dc-note.is-good { background: rgb(23 137 94 / .08); color: #0f6e4a; box-shadow: inset 0 0 0 1px rgb(23 137 94 / .2); }
    .dc-note.is-warn { background: #fff6d6; color: var(--warn); box-shadow: inset 0 0 0 1px rgb(246 190 0 / .35); }
    .dark .dc-note.is-good { color: #5fd3a2; } .dark .dc-note.is-warn { background: rgb(246 190 0 / .1); color: #f6be00; }
    .dc-warn { display: flex; flex-direction: column; gap: .5rem; }
    .dc-warn__row { display: flex; align-items: center; justify-content: space-between; gap: 1rem; }
    .dc-ai { flex-shrink: 0; padding: .3rem .7rem; border-radius: .5rem; font-size: 12.5px; font-weight: 700; color: #4b33c9; background: #fff; box-shadow: inset 0 0 0 1px rgb(124 92 255 / .35); cursor: pointer; white-space: nowrap; }
    .dc-ai:disabled { opacity: .6; cursor: wait; }
    .dc-answer { padding: .6rem .8rem; border-radius: .5rem; background: #f4f1ff; color: #2e2466; font-size: 13px; line-height: 1.5; white-space: pre-line; }
    .dc-answer.is-off { background: #fff; color: var(--muted); }
    .dark .dc-answer { background: rgb(124 92 255 / .12); color: #ddd6fe; }
    .dc-search { display: flex; gap: .5rem; max-width: 640px; }
    .dc-search input { flex: 1; padding: .7rem .9rem; border-radius: .75rem; border: 0; box-shadow: inset 0 0 0 1px #cbd5e1; font: inherit; font-size: 15px; background: #fff; color: #0e2433; }
    .dc-search input:focus-visible, .dc-btn:focus-visible { outline: 3px solid #f6be00; outline-offset: 2px; }
    .dc-btn { padding: 0 1.1rem; border-radius: .75rem; border: 0; font-weight: 800; background: #f6be00; color: #111a21; cursor: pointer; }
    .dc-two { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 1.25rem; }
    @media (max-width: 900px) { .dc-two { grid-template-columns: 1fr; } }
    .dc-h { font-size: 14px; }
    .dc-line { display: flex; flex-direction: column; gap: .15rem; padding: .65rem .9rem; border-radius: .6rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); font-size: 13.5px; }
    .dc-line.is-ours { box-shadow: inset 3px 0 0 #0e2433, inset 0 0 0 1px var(--line); }
    .dc-line small { color: var(--muted); font-size: 12.5px; }
    .dc-line__top { display: flex; align-items: center; justify-content: space-between; gap: .75rem; }
    .dc-remark { font-style: italic; }
    .dc-pill { flex-shrink: 0; padding: .1rem .55rem; border-radius: 9999px; font-size: 11.5px; font-weight: 800; background: #f1f5f9; color: #64748b; }
    .dc-pill.is-saved { background: rgb(23 137 94 / .12); color: #17895e; } .dc-pill.is-refused, .dc-pill.is-failed { background: rgb(214 66 54 / .12); color: #d64236; }
    .dc-pill.is-not_found, .dc-pill.is-needs_mapping { background: #fff6d6; color: #8a6400; }
    .dc-help { font-size: 13px; color: var(--muted); margin: 0; }
    .dc-list { display: flex; flex-direction: column; gap: .375rem; }
    .dc-row { display: flex; align-items: center; justify-content: space-between; gap: 1rem; padding: .5rem 1rem; border-radius: .5rem; font-size: 13px; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-row code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12.5px; }
    .dc-row .is-off { color: var(--muted); font-style: italic; }
    .dc-row .is-bad { color: var(--bad); }
    .dc-pair { display: flex; align-items: center; gap: .75rem; padding: 1rem; border-radius: .75rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); flex-wrap: wrap; }
    .dc-pair > span { display: flex; flex-direction: column; flex: 1; min-width: 16rem; }
    .dc-pair b { font-size: 14px; } .dc-pair small { font-size: 12.5px; color: var(--muted); }
    .dc-code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 30px; font-weight: 900; letter-spacing: .12em; }
    .dc-switch { display: flex; align-items: center; gap: .75rem; width: 100%; padding: .75rem 1rem; border-radius: .75rem; text-align: left; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); cursor: pointer; }
    .dc-switch:focus-visible { outline: 2px solid #f6be00; outline-offset: 2px; }
    .dc-switch > span:first-child { display: flex; flex-direction: column; flex: 1; }
    .dc-switch b { font-size: 14px; } .dc-switch small { font-size: 12.5px; color: var(--muted); }
    .dc-track { position: relative; flex-shrink: 0; width: 2.75rem; height: 1.5rem; border-radius: 9999px; background: #cbd5e1; transition: background .15s; }
    .dc-track::after { content: ''; position: absolute; top: .125rem; left: .125rem; width: 1.25rem; height: 1.25rem; border-radius: 9999px; background: #fff; box-shadow: 0 1px 2px rgb(0 0 0 / .25); transition: left .15s; }
    .dc-track.is-on { background: var(--good); } .dc-track.is-on::after { left: 1.375rem; }
    .dc-env { margin: 0; padding: 1rem 1.25rem; border-radius: .75rem; font: 13px/1.7 ui-monospace, SFMono-Regular, Menlo, monospace; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); overflow-x: auto; }
    .dc-env span { color: var(--muted); }
    .dc-mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-weight: 700; }
    @media (prefers-reduced-motion: reduce) { .dc-track, .dc-track::after { transition: none; } }
</style>
