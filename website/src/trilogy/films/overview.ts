import { createOverviewSculpture, createOverviewStage } from '../sculpture/overview';
import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

export const OVERVIEW_TIMELINE: TimelineData = {
  title: 'Skerne · Product overview',
  scenes: [
    {
      index: 0,
      id: 'hook',
      title: 'Why inside guardrails fail',
      start: 0,
      end: 32.31,
      duration: 32.31,
      lines: [
        {
          index: 0,
          text: 'People approve 95% of agent prompts until they stop reading, so they turn them off. Instructions get silently ignored. Auto-mode puts another probabilistic model in charge, and it can still be tricked. Even deterministic hooks break when the agent has full access on the same machine.',
          start: 0.3,
          end: 18.3,
          localStart: 0.3,
          localEnd: 18.3,
          duration: 18,
        },
        {
          index: 1,
          text: 'Agents need their own computers, and a plain VM is only step one. Inside a plain VM, your real keys still sit on disk, external calls leave unchecked, and you have to take the agent\'s word for what it did.',
          start: 18.86,
          end: 31.66,
          localStart: 18.86,
          localEnd: 31.66,
          duration: 12.8,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control moves outside',
      start: 32.31,
      end: 59.05,
      duration: 26.74,
      lines: [
        {
          index: 0,
          text: 'Skerne moves control outside.',
          start: 32.59,
          end: 34.43,
          localStart: 0.28,
          localEnd: 2.12,
          duration: 1.84,
        },
        {
          index: 1,
          text: 'You keep your usual agents and editors, and your agents get their own isolated macOS or Linux computers on your machines. Inside, they have sudo and run whatever software the work needs, like Docker, a browser, or Xcode, on their own screen without touching your mouse, focus, or ports. Nothing they run can reach your machine, your local network, or turn Skerne off.',
          start: 34.83,
          end: 58.43,
          localStart: 2.52,
          localEnd: 26.12,
          duration: 23.6,
        },
      ],
    },
    {
      index: 2,
      id: 'boundary',
      title: 'Keys and the boundary',
      start: 59.05,
      end: 92.65,
      duration: 33.6,
      lines: [
        {
          index: 0,
          text: 'Your real keys and tokens never enter the computer, so an agent can never stumble onto a stray key or leak it. It only sees placeholders, swapped outside strictly for allowed services and scrubbed from replies.',
          start: 59.33,
          end: 72.77,
          localStart: 0.28,
          localEnd: 13.72,
          duration: 13.44,
        },
        {
          index: 1,
          text: 'Rules and extensions can act on traffic crossing the boundary, going out or coming back. Routine work runs without interruption, while rules block a host, snapshot the disk, hold a call that matters for you, or run any check in another computer or on a fresh fork, from simulating a transaction to scanning a response.',
          start: 72.93,
          end: 91.97,
          localStart: 13.88,
          localEnd: 32.92,
          duration: 19.04,
        },
      ],
    },
    {
      index: 3,
      id: 'record',
      title: 'Outside record and receipts',
      start: 92.65,
      end: 111.9,
      duration: 19.25,
      lines: [
        {
          index: 0,
          text: 'Every disk change and network call, including every call to a model, lands in an outside record nothing inside can edit. You get a clean receipt for every run, and extensions can audit that record for hidden behavior, like faked test passes, quiet logic changes, or edits left out of its summary.',
          start: 92.93,
          end: 111.25,
          localStart: 0.28,
          localEnd: 18.6,
          duration: 18.32,
        },
      ],
    },
    {
      index: 4,
      id: 'scale',
      title: 'Rewind, forks and extensions',
      start: 111.9,
      end: 157.25,
      duration: 45.35,
      lines: [
        {
          index: 0,
          text: 'Skerne takes checkpoints while agents work. One click rewinds the whole computer, including its files, packages, and local state. You can also fork a checkpoint into parallel runs.',
          start: 112.18,
          end: 123.7,
          localStart: 0.28,
          localEnd: 11.8,
          duration: 11.52,
        },
        {
          index: 1,
          text: 'Everything ships as deterministic primitives you can build on. Add extensions like spend budgets or request checks, and test them on past records first. Each runs whatever code you write in its own isolated computer, with its own boundary rules and the same uneditable outside record you or your agents can inspect. To act on your other computers, Skerne provides tools to read records, show alerts, and take protective actions like holding, pausing, or denying. None of those tools are destructive, and only your rules or you can allow access.',
          start: 123.94,
          end: 156.58,
          localStart: 12.04,
          localEnd: 44.68,
          duration: 32.64,
        },
      ],
    },
    {
      index: 5,
      id: 'close',
      title: 'Summary',
      start: 157.25,
      end: 161.25,
      duration: 4,
      lines: [],
    },
  ],
  totalDuration: 161.25,
  audioDuration: 161.7,
};

export const OVERVIEW_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.3,
    end: 6.14,
    text: 'People approve 95% of agent prompts until they stop reading, so they turn them off.',
  },
  {
    index: 2,
    start: 6.38,
    end: 8.7,
    text: 'Instructions get silently ignored.',
  },
  {
    index: 3,
    start: 8.94,
    end: 13.58,
    text: 'Auto-mode puts another probabilistic model in charge, and it can still be tricked.',
  },
  {
    index: 4,
    start: 13.82,
    end: 18.3,
    text: 'Even deterministic hooks break when the agent has full access on the same machine.',
  },
  {
    index: 5,
    start: 18.86,
    end: 23.18,
    text: 'Agents need their own computers, and a plain VM is only step one.',
  },
  {
    index: 6,
    start: 23.42,
    end: 27.1,
    text: 'Inside a plain VM, your real keys still sit on disk,',
  },
  {
    index: 7,
    start: 27.34,
    end: 31.66,
    text: 'external calls leave unchecked, and you have to take the agent\'s word for what it did.',
  },
  {
    index: 8,
    start: 32.59,
    end: 34.43,
    text: 'Skerne moves control outside.',
  },
  {
    index: 9,
    start: 34.83,
    end: 37.07,
    text: 'You keep your usual agents and editors,',
  },
  {
    index: 10,
    start: 37.11,
    end: 42.23,
    text: 'and your agents get their own isolated macOS or Linux computers on your machines.',
  },
  {
    index: 11,
    start: 42.51,
    end: 47.23,
    text: 'Inside, they have sudo and run whatever software the work needs, like Docker,',
  },
  {
    index: 12,
    start: 47.31,
    end: 52.99,
    text: 'a browser, or Xcode, on their own screen without touching your mouse, focus, or ports.',
  },
  {
    index: 13,
    start: 53.63,
    end: 58.43,
    text: 'Nothing they run can reach your machine, your local network, or turn Skerne off.',
  },
  {
    index: 14,
    start: 59.33,
    end: 62.53,
    text: 'Your real keys and tokens never enter the computer,',
  },
  {
    index: 15,
    start: 62.61,
    end: 66.37,
    text: 'so an agent can never stumble onto a stray key or leak it.',
  },
  {
    index: 16,
    start: 66.45,
    end: 68.21,
    text: 'It only sees placeholders,',
  },
  {
    index: 17,
    start: 68.29,
    end: 72.77,
    text: 'swapped outside strictly for allowed services and scrubbed from replies.',
  },
  {
    index: 18,
    start: 72.93,
    end: 76.13,
    text: 'Rules and extensions can act on traffic crossing the boundary,',
  },
  {
    index: 19,
    start: 76.29,
    end: 78.05,
    text: 'going out or coming back.',
  },
  {
    index: 20,
    start: 78.25,
    end: 82.05,
    text: 'Routine work runs without interruption, while rules block a host,',
  },
  {
    index: 21,
    start: 82.13,
    end: 85.143,
    text: 'snapshot the disk, hold a call that matters for you,',
  },
  {
    index: 22,
    start: 85.197,
    end: 88.69,
    text: 'or run any check in another computer or on a fresh fork,',
  },
  {
    index: 23,
    start: 88.81,
    end: 91.97,
    text: 'from simulating a transaction to scanning a response.',
  },
  {
    index: 24,
    start: 92.93,
    end: 97.17,
    text: 'Every disk change and network call, including every call to a model,',
  },
  {
    index: 25,
    start: 97.25,
    end: 100.37,
    text: 'lands in an outside record nothing inside can edit.',
  },
  {
    index: 26,
    start: 100.77,
    end: 103.09,
    text: 'You get a clean receipt for every run,',
  },
  {
    index: 27,
    start: 103.13,
    end: 106.21,
    text: 'and extensions can audit that record for hidden behavior,',
  },
  {
    index: 28,
    start: 106.33,
    end: 111.25,
    text: 'like faked test passes, quiet logic changes, or edits left out of its summary.',
  },
  {
    index: 29,
    start: 112.18,
    end: 114.66,
    text: 'Skerne takes checkpoints while agents work.',
  },
  {
    index: 30,
    start: 115.06,
    end: 120.26,
    text: 'One click rewinds the whole computer, including its files, packages, and local state.',
  },
  {
    index: 31,
    start: 120.66,
    end: 123.7,
    text: 'You can also fork a checkpoint into parallel runs.',
  },
  {
    index: 32,
    start: 123.94,
    end: 127.14,
    text: 'Everything ships as deterministic primitives you can build on.',
  },
  {
    index: 33,
    start: 127.54,
    end: 130.5,
    text: 'Add extensions like spend budgets or request checks,',
  },
  {
    index: 34,
    start: 130.58,
    end: 132.66,
    text: 'and test them on past records first.',
  },
  {
    index: 35,
    start: 132.9,
    end: 136.58,
    text: 'Each runs whatever code you write in its own isolated computer,',
  },
  {
    index: 36,
    start: 136.66,
    end: 139.86,
    text: 'with its own boundary rules and the same uneditable outside',
  },
  {
    index: 37,
    start: 139.94,
    end: 142.66,
    text: 'record you or your agents can inspect.',
  },
  {
    index: 38,
    start: 142.74,
    end: 146.74,
    text: 'To act on your other computers, Skerne provides tools to read records,',
  },
  {
    index: 39,
    start: 146.82,
    end: 151.54,
    text: 'show alerts, and take protective actions like holding, pausing, or denying.',
  },
  {
    index: 40,
    start: 151.62,
    end: 156.58,
    text: 'None of those tools are destructive, and only your rules or you can allow access.',
  },
];

// Typographic stand-in used only where no 2D canvas exists (a test runner); browsers draw the sculpture.
function makeFallbackScene(host: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
  host.innerHTML = `
    <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:22px;padding:120px;text-align:center;">
      <div class="st-mono" style="font-size:20px;letter-spacing:0.12em;text-transform:uppercase;color:var(--st-muted);">${meta.title}</div>
      <div style="max-width:1180px;font-family:var(--sans);font-size:38px;line-height:1.35;color:var(--st-ink);">${meta.lines.map((l) => l.text).join(' ') || 'Skerne · Free and open source'}</div>
    </div>
  `;
  return () => {
    E.setCamera(960, 540, 1);
  };
}

export const overviewFilm: FilmModule = {
  id: 'overview',
  timeline: OVERVIEW_TIMELINE,
  subtitles: OVERVIEW_SUBTITLES,
  blueprint: false,
  xfade: 0.56,
  previewTime: 36.0,
  // The idle poster is the computer breathing with its agents, so it keeps moving before playback.
  idleAnimated: true,
  createStage: createOverviewStage,
  createSculpture: createOverviewSculpture,
  poster(host: HTMLElement, E: StageEngineApi) {
    host.innerHTML = `
      <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:24px;">
        ${E.SKERNE_MARK(76)}
        <div class="st-mono" style="font-size:22px;letter-spacing:0.08em;text-transform:uppercase;color:var(--st-muted);">Skerne · Product overview</div>
      </div>
    `;
  },
  scenes: {
    hook: makeFallbackScene,
    flip: makeFallbackScene,
    boundary: makeFallbackScene,
    record: makeFallbackScene,
    scale: makeFallbackScene,
    close: makeFallbackScene,
  },
};
