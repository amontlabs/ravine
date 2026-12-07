import { createOverviewSculpture, createOverviewStage } from '../sculpture/overview';
import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

export const OVERVIEW_TIMELINE: TimelineData = {
  title: 'Ravine · Product overview',
  scenes: [
    {
      index: 0,
      id: 'hook',
      title: 'Why inside guardrails fail',
      start: 0,
      end: 32.15,
      duration: 32.15,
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
          end: 31.5,
          localStart: 18.86,
          localEnd: 31.5,
          duration: 12.64,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control moves outside',
      start: 32.15,
      end: 57.85,
      duration: 25.7,
      lines: [
        {
          index: 0,
          text: 'Ravine moves control outside.',
          start: 32.43,
          end: 34.47,
          localStart: 0.28,
          localEnd: 2.32,
          duration: 2.04,
        },
        {
          index: 1,
          text: 'You keep your usual agents and editors, and your agents get their own isolated macOS or Linux computers on your machines. Inside, they have sudo and run whatever software the work needs, like Docker, a browser, or Xcode, on their own screen without touching your mouse, focus, or ports. Nothing they run can reach your machine, your local network, or turn Ravine off.',
          start: 34.67,
          end: 57.23,
          localStart: 2.52,
          localEnd: 25.08,
          duration: 22.56,
        },
      ],
    },
    {
      index: 2,
      id: 'boundary',
      title: 'Keys and the boundary',
      start: 57.85,
      end: 91.61,
      duration: 33.76,
      lines: [
        {
          index: 0,
          text: 'Your real keys and tokens never enter the computer, so an agent can never stumble onto a stray key or leak it. It only sees placeholders, swapped outside strictly for allowed services and scrubbed from replies.',
          start: 58.13,
          end: 71.49,
          localStart: 0.28,
          localEnd: 13.64,
          duration: 13.36,
        },
        {
          index: 1,
          text: 'Rules and extensions can act on traffic crossing the boundary, going out or coming back. Routine work runs without interruption, while rules block a host, snapshot the disk, hold a call that matters for you, or run any check in another computer or on a fresh fork, from simulating a transaction to scanning a response.',
          start: 71.73,
          end: 90.93,
          localStart: 13.88,
          localEnd: 33.08,
          duration: 19.2,
        },
      ],
    },
    {
      index: 3,
      id: 'record',
      title: 'Outside record and receipts',
      start: 91.61,
      end: 110.7,
      duration: 19.09,
      lines: [
        {
          index: 0,
          text: 'Every disk change and network call, including every call to a model, lands in an outside record nothing inside can edit. You get a clean receipt for every run, and extensions can audit that record for hidden behavior, like faked test passes, quiet logic changes, or edits left out of its summary.',
          start: 91.89,
          end: 110.05,
          localStart: 0.28,
          localEnd: 18.44,
          duration: 18.16,
        },
      ],
    },
    {
      index: 4,
      id: 'scale',
      title: 'Rewind, forks and extensions',
      start: 110.7,
      end: 155.73,
      duration: 45.03,
      lines: [
        {
          index: 0,
          text: 'Ravine takes checkpoints while agents work. One click rewinds the whole computer, including its files, packages, and local state. You can also fork a checkpoint into parallel runs.',
          start: 110.98,
          end: 122.5,
          localStart: 0.28,
          localEnd: 11.8,
          duration: 11.52,
        },
        {
          index: 1,
          text: 'Everything ships as deterministic primitives you can build on. Add extensions like spend budgets or request checks, and test them on past records first. Each runs whatever code you write in its own isolated computer, with its own boundary rules and the same uneditable outside record you or your agents can inspect. To act on your other computers, Ravine provides tools to read records, show alerts, and take protective actions like holding, pausing, or denying. None of those tools are destructive, and only your rules or you can allow access.',
          start: 122.7,
          end: 155.06,
          localStart: 12,
          localEnd: 44.36,
          duration: 32.36,
        },
      ],
    },
    {
      index: 5,
      id: 'close',
      title: 'Summary',
      start: 155.73,
      end: 159.73,
      duration: 4,
      lines: [],
    },
  ],
  totalDuration: 159.73,
  audioDuration: 160.18,
};

export const OVERVIEW_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.3,
    end: 5.82,
    text: 'People approve 95% of agent prompts until they stop reading, so they turn them off.',
  },
  {
    index: 2,
    start: 6.3,
    end: 8.62,
    text: 'Instructions get silently ignored.',
  },
  {
    index: 3,
    start: 8.86,
    end: 13.66,
    text: 'Auto-mode puts another probabilistic model in charge, and it can still be tricked.',
  },
  {
    index: 4,
    start: 13.9,
    end: 18.3,
    text: 'Even deterministic hooks break when the agent has full access on the same machine.',
  },
  {
    index: 5,
    start: 18.86,
    end: 22.94,
    text: 'Agents need their own computers, and a plain VM is only step one.',
  },
  {
    index: 6,
    start: 23.42,
    end: 26.94,
    text: 'Inside a plain VM, your real keys still sit on disk,',
  },
  {
    index: 7,
    start: 27.18,
    end: 31.5,
    text: 'external calls leave unchecked, and you have to take the agent\'s word for what it did.',
  },
  {
    index: 8,
    start: 32.43,
    end: 34.47,
    text: 'Ravine moves control outside.',
  },
  {
    index: 9,
    start: 34.67,
    end: 36.91,
    text: 'You keep your usual agents and editors,',
  },
  {
    index: 10,
    start: 36.95,
    end: 41.95,
    text: 'and your agents get their own isolated macOS or Linux computers on your machines.',
  },
  {
    index: 11,
    start: 42.19,
    end: 46.75,
    text: 'Inside, they have sudo and run whatever software the work needs, like Docker,',
  },
  {
    index: 12,
    start: 46.83,
    end: 52.39,
    text: 'a browser, or Xcode, on their own screen without touching your mouse, focus, or ports.',
  },
  {
    index: 13,
    start: 52.67,
    end: 57.23,
    text: 'Nothing they run can reach your machine, your local network, or turn Ravine off.',
  },
  {
    index: 14,
    start: 58.13,
    end: 61.41,
    text: 'Your real keys and tokens never enter the computer,',
  },
  {
    index: 15,
    start: 61.49,
    end: 65.05,
    text: 'so an agent can never stumble onto a stray key or leak it.',
  },
  {
    index: 16,
    start: 65.25,
    end: 67.09,
    text: 'It only sees placeholders,',
  },
  {
    index: 17,
    start: 67.17,
    end: 71.49,
    text: 'swapped outside strictly for allowed services and scrubbed from replies.',
  },
  {
    index: 18,
    start: 71.73,
    end: 75.09,
    text: 'Rules and extensions can act on traffic crossing the boundary,',
  },
  {
    index: 19,
    start: 75.25,
    end: 76.81,
    text: 'going out or coming back.',
  },
  {
    index: 20,
    start: 77.01,
    end: 81.17,
    text: 'Routine work runs without interruption, while rules block a host,',
  },
  {
    index: 21,
    start: 81.41,
    end: 84.21,
    text: 'snapshot the disk, hold a call that matters for you,',
  },
  {
    index: 22,
    start: 84.25,
    end: 87.81,
    text: 'or run any check in another computer or on a fresh fork,',
  },
  {
    index: 23,
    start: 87.89,
    end: 90.93,
    text: 'from simulating a transaction to scanning a response.',
  },
  {
    index: 24,
    start: 91.89,
    end: 96.13,
    text: 'Every disk change and network call, including every call to a model,',
  },
  {
    index: 25,
    start: 96.21,
    end: 99.33,
    text: 'lands in an outside record nothing inside can edit.',
  },
  {
    index: 26,
    start: 99.73,
    end: 101.89,
    text: 'You get a clean receipt for every run,',
  },
  {
    index: 27,
    start: 101.93,
    end: 105.01,
    text: 'and extensions can audit that record for hidden behavior,',
  },
  {
    index: 28,
    start: 105.13,
    end: 110.05,
    text: 'like faked test passes, quiet logic changes, or edits left out of its summary.',
  },
  {
    index: 29,
    start: 110.98,
    end: 113.86,
    text: 'Ravine takes checkpoints while agents work.',
  },
  {
    index: 30,
    start: 113.94,
    end: 119.22,
    text: 'One click rewinds the whole computer, including its files, packages, and local state.',
  },
  {
    index: 31,
    start: 119.3,
    end: 122.5,
    text: 'You can also fork a checkpoint into parallel runs.',
  },
  {
    index: 32,
    start: 122.7,
    end: 126.02,
    text: 'Everything ships as deterministic primitives you can build on.',
  },
  {
    index: 33,
    start: 126.1,
    end: 129.06,
    text: 'Add extensions like spend budgets or request checks,',
  },
  {
    index: 34,
    start: 129.14,
    end: 131.46,
    text: 'and test them on past records first.',
  },
  {
    index: 35,
    start: 131.58,
    end: 135.14,
    text: 'Each runs whatever code you write in its own isolated computer,',
  },
  {
    index: 36,
    start: 135.18,
    end: 138.42,
    text: 'with its own boundary rules and the same uneditable outside',
  },
  {
    index: 37,
    start: 138.5,
    end: 141.22,
    text: 'record you or your agents can inspect.',
  },
  {
    index: 38,
    start: 141.3,
    end: 145.22,
    text: 'To act on your other computers, Ravine provides tools to read records,',
  },
  {
    index: 39,
    start: 145.34,
    end: 149.94,
    text: 'show alerts, and take protective actions like holding, pausing, or denying.',
  },
  {
    index: 40,
    start: 150.02,
    end: 155.06,
    text: 'None of those tools are destructive, and only your rules or you can allow access.',
  },
];

// Typographic stand-in used only where no 2D canvas exists (a test runner); browsers draw the sculpture.
function makeFallbackScene(host: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
  host.innerHTML = `
    <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:22px;padding:120px;text-align:center;">
      <div class="st-mono" style="font-size:20px;letter-spacing:0.12em;text-transform:uppercase;color:var(--st-muted);">${meta.title}</div>
      <div style="max-width:1180px;font-family:var(--sans);font-size:38px;line-height:1.35;color:var(--st-ink);">${meta.lines.map((l) => l.text).join(' ') || 'Ravine · Free and open source'}</div>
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
        ${E.RAVINE_MARK(76)}
        <div class="st-mono" style="font-size:22px;letter-spacing:0.08em;text-transform:uppercase;color:var(--st-muted);">Ravine · Product overview</div>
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
