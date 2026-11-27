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
    .dc-grid--4 { grid-template-columns: repeat(4, minmax(0, 1fr)); }
    @media (max-width: 1100px) { .dc-grid--4 { grid-template-columns: repeat(2, minmax(0, 1fr)); } }
    .dc-bar { height: .45rem; border-radius: 9999px; background: #e2e8f0; overflow: hidden; }
    .dc-bar > span { display: block; height: 100%; border-radius: 9999px; }
    .is-good { } .dc-bar .is-good { background: var(--good); } .dc-bar .is-warn { background: #f6be00; } .dc-bar .is-blue { background: #2f6fb0; } .dc-bar .is-gray { background: #94a3b8; }
    .dc-tabs { display: flex; gap: .5rem; flex-wrap: wrap; }
    .dc-tab { height: 2.4rem; padding: 0 1rem; border-radius: .75rem; font-size: 13.5px; font-weight: 700; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); color: var(--navy); cursor: pointer; }
    .dc-tab.is-on { background: #0e2433; color: #fff; box-shadow: none; }
    .dc-two--wide { grid-template-columns: minmax(0, 1.15fr) minmax(0, 1fr); align-items: start; }
    .dc-box { display: flex; flex-direction: column; gap: .75rem; padding: 1.4rem; border-radius: 1rem; box-shadow: inset 0 0 0 1px var(--line); }
    .dc-h2 { font-size: 17px; font-weight: 800; }
    .dc-step { font-size: 13px; font-weight: 700; margin-top: .25rem; }
    .dc-choice { display: flex; flex-direction: column; align-items: flex-start; gap: .1rem; padding: .6rem .75rem; border-radius: .75rem; text-align: left; background: #fff; box-shadow: inset 0 0 0 1px var(--line); cursor: pointer; color: var(--navy); }
    .dc-choice b { font-size: 13.5px; } .dc-choice small { font-size: 11.5px; color: var(--muted); }
    .dc-choice.is-on { background: #e8f1fb; box-shadow: inset 0 0 0 2px #0e2433; }
    .dark .dc-choice, .dark .dc-choice.is-on { background: transparent; }
    .dc-mini { display: flex; flex-direction: column; padding: .5rem .75rem; border-radius: .5rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-mini small { font-size: 11.5px; color: var(--muted); } .dc-mini b { font-size: 14.5px; }
    .dc-inline { display: flex; align-items: center; gap: .6rem; flex-wrap: wrap; }
    .dc-btn2 { height: 2.6rem; padding: 0 1.1rem; border: 0; border-radius: .75rem; font-weight: 800; font-size: 13.5px; cursor: pointer; }
    .dc-btn2.is-dark { background: #0e2433; color: #fff; } .dc-btn2.is-go { background: #f6be00; color: #111a21; } .dc-btn2.is-done { background: var(--good); color: #fff; }
    .dc-btn2.is-red { background: var(--bad); color: #fff; } .dc-btn2.is-off, .dc-btn2:disabled { background: #e2e8f0; color: #94a3b8; cursor: not-allowed; }
    .dc-btn3 { padding: .35rem .7rem; border-radius: .5rem; font-size: 12.5px; font-weight: 700; background: #fff; box-shadow: inset 0 0 0 1px var(--line); color: var(--navy); cursor: pointer; }
    .dc-btn3:disabled { opacity: .5; cursor: not-allowed; } .dc-btn3.is-red-t { color: var(--bad); }
    .dc-file { display: flex; align-items: center; gap: .75rem; padding: .75rem 1rem; border-radius: .75rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-file__icon { font-size: 22px; } .dc-file__name { display: flex; flex-direction: column; flex: 1; min-width: 0; }
    .dc-file__name b { font-family: ui-monospace, Menlo, monospace; font-size: 13px; word-break: break-all; } .dc-file__name small { font-size: 12px; color: var(--muted); }
    .dc-tick { display: flex; align-items: center; gap: .75rem; padding: .75rem 1rem; border-radius: .75rem; box-shadow: inset 0 0 0 1px var(--line); font-size: 13.5px; cursor: pointer; }
    .dc-tick.is-on { background: rgb(23 137 94 / .06); box-shadow: inset 0 0 0 1px rgb(23 137 94 / .3); } .dc-tick.is-off { opacity: .55; cursor: not-allowed; }
    .dc-note.is-plain { background: var(--soft); color: var(--muted); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-mono-s { font-family: ui-monospace, Menlo, monospace; font-size: 12px; }
    .dc-muted { color: var(--muted); font-size: 12.5px; }
    .dc-dates { display: flex; gap: 1rem; } .dc-dates input, .dc-input { padding: .5rem .7rem; border-radius: .6rem; border: 0; box-shadow: inset 0 0 0 1px #cbd5e1; font: inherit; background: #fff; color: #0e2433; }
    .dc-input { flex: 1; min-width: 14rem; }
    .dc-drop { display: flex; flex-direction: column; align-items: center; justify-content: center; gap: .35rem; height: 160px; border-radius: 1rem; border: 2px dashed #cbd5e1; background: var(--soft); cursor: pointer; text-align: center; }
    .dc-drop:focus-within { outline: 3px solid #f6be00; } .dc-drop__icon { font-size: 26px; } .dc-drop small { color: var(--muted); font-size: 12.5px; }
    .dc-sr { position: absolute; width: 1px; height: 1px; opacity: 0; }
    .dc-table { border-radius: .75rem; box-shadow: inset 0 0 0 1px var(--line); overflow: hidden; }
    .dc-tr { display: grid; grid-template-columns: 1.1fr .7fr 1.5fr 1.4fr 1.3fr .7fr; gap: .5rem; align-items: center; padding: .55rem 1rem; border-top: 1px solid var(--line); font-size: 13px; }
    .dc-th { border-top: 0; background: var(--soft); font-size: 12px; font-weight: 700; color: var(--muted); }
    .dc-brow { display: grid; grid-template-columns: minmax(0, 1.3fr) minmax(0, 1fr) auto; }
    .dc-nowrap { flex-wrap: nowrap; }
    .dc-keep { display: flex; flex-direction: column; gap: .4rem; }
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
