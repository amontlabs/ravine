import { createOverviewSculpture, createOverviewStage } from '../sculpture/overview';
import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

export const OVERVIEW_TIMELINE: TimelineData = {
  title: 'Ravine · Product overview',
  scenes: [
    {
      index: 0,
      id: 'hook',
      title: 'Why inside controls fail',
      start: 0,
      end: 31.59,
      duration: 31.59,
      lines: [
        {
          index: 0,
          text: 'In Anthropic\'s study, users approved 97% of permission prompts until approvals lost meaning and got turned off. Prompt instructions rely on self-policing. Auto-mode classifiers guess what to allow and can still be tricked. Same-machine hooks break when the agent controls the system.',
          start: 0.3,
          end: 18.54,
          localStart: 0.3,
          localEnd: 18.54,
          duration: 18.24,
        },
        {
          index: 1,
          text: 'Agents need computers of their own, and a plain virtual machine isn\'t enough. Inside a plain VM, keys still live on disk, outbound calls leave unchecked and you only have the agent\'s word for what happened.',
          start: 18.94,
          end: 30.94,
          localStart: 18.94,
          localEnd: 30.94,
          duration: 12,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control outside the VM',
      start: 31.59,
      end: 57.69,
      duration: 26.1,
      lines: [
        {
          index: 0,
          text: 'With Ravine, control lives outside the VM.',
          start: 31.87,
          end: 34.91,
          localStart: 0.28,
          localEnd: 3.32,
          duration: 3.04,
        },
        {
          index: 1,
          text: 'Keep the agents and editors you already use, while each agent gets an isolated macOS or Linux computer on your machine. Inside, they have sudo and run full software like Docker, a browser or Xcode on their own screen without touching your mouse, focus or ports. Nothing inside can reach your host or local network, or turn Ravine off.',
          start: 35.39,
          end: 57.07,
          localStart: 3.8,
          localEnd: 25.48,
          duration: 21.68,
        },
      ],
    },
    {
      index: 2,
      id: 'boundary',
      title: 'Rules and secrets',
      start: 57.69,
      end: 92.33,
      duration: 34.64,
      lines: [
        {
          index: 0,
          text: 'Your real keys and tokens never enter the computer, so agents can\'t read or leak them. Inside, they see only placeholders. Ravine swaps in the real key outside for allowed hosts and scrubs replies on the way back.',
          start: 57.97,
          end: 71.81,
          localStart: 0.28,
          localEnd: 14.12,
          duration: 13.84,
        },
        {
          index: 1,
          text: 'Rules and extensions inspect traffic crossing the boundary in both directions. Routine work runs uninterrupted, while rules block a host, take a checkpoint or hold a sensitive call for your approval. Extensions can also run checks in another computer or a disposable fork, like simulating a deploy or scanning a response.',
          start: 72.21,
          end: 91.65,
          localStart: 14.52,
          localEnd: 33.96,
          duration: 19.44,
        },
      ],
    },
    {
      index: 3,
      id: 'record',
      title: 'Outside record and receipts',
      start: 92.33,
      end: 110.62,
      duration: 18.29,
      lines: [
        {
          index: 0,
          text: 'Every disk write and network call, including every model call, lands outside the VM as untamperable facts. Every run produces a receipt, and extensions can audit that record against the agent\'s summary to catch faked test passes, unmentioned logic changes or skipped edits.',
          start: 92.61,
          end: 109.97,
          localStart: 0.28,
          localEnd: 17.64,
          duration: 17.36,
        },
      ],
    },
    {
      index: 4,
      id: 'scale',
      title: 'Rewind, forks and extensions',
      start: 110.62,
      end: 155.65,
      duration: 45.03,
      lines: [
        {
          index: 0,
          text: 'Ravine takes whole-computer checkpoints as agents work, covering files, packages and local databases that Git leaves out. Rewind any time, or fork a checkpoint into parallel runs, each scoped to its own secrets.',
          start: 110.9,
          end: 125.22,
          localStart: 0.28,
          localEnd: 14.6,
          duration: 14.32,
        },
        {
          index: 1,
          text: 'Ravine\'s core is only these deterministic primitives, built for you to compose on top. Add extensions like spend budgets or request checks and replay them against past records first. Each extension runs code in its own isolated VM with its own rules and outside record. A scoped API lets them read the record, raise alerts and take protective actions like holding, pausing or denying calls. None can destroy state, and only you or your rules can grant access.',
          start: 125.46,
          end: 154.98,
          localStart: 14.84,
          localEnd: 44.36,
          duration: 29.52,
        },
      ],
    },
    {
      index: 5,
      id: 'close',
      title: 'End',
      start: 155.65,
      end: 159.65,
      duration: 4,
      lines: [],
    },
  ],
  totalDuration: 159.65,
  audioDuration: 160.1,
};

export const OVERVIEW_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.3,
    end: 1.82,
    text: 'In Anthropic\'s study,',
  },
  {
    index: 2,
    start: 1.9,
    end: 5.42,
    text: 'users approved 97% of permission prompts until',
  },
  {
    index: 3,
    start: 5.58,
    end: 8.06,
    text: 'approvals lost meaning and got turned off.',
  },
  {
    index: 4,
    start: 8.3,
    end: 11.06,
    text: 'Prompt instructions rely on self-policing.',
  },
  {
    index: 5,
    start: 11.26,
    end: 15.02,
    text: 'Auto-mode classifiers guess what to allow and can still be tricked.',
  },
  {
    index: 6,
    start: 15.42,
    end: 18.54,
    text: 'Same-machine hooks break when the agent controls the system.',
  },
  {
    index: 7,
    start: 18.94,
    end: 23.38,
    text: 'Agents need computers of their own, and a plain virtual machine isn\'t enough.',
  },
  {
    index: 8,
    start: 23.58,
    end: 26.62,
    text: 'Inside a plain VM, keys still live on disk,',
  },
  {
    index: 9,
    start: 26.74,
    end: 30.94,
    text: 'outbound calls leave unchecked and you only have the agent\'s word for what happened.',
  },
  {
    index: 10,
    start: 31.87,
    end: 34.91,
    text: 'With Ravine, control lives outside the VM.',
  },
  {
    index: 11,
    start: 35.39,
    end: 37.95,
    text: 'Keep the agents and editors you already use,',
  },
  {
    index: 12,
    start: 38.07,
    end: 42.83,
    text: 'while each agent gets an isolated macOS or Linux computer on your machine.',
  },
  {
    index: 13,
    start: 43.11,
    end: 46.51,
    text: 'Inside, they have sudo and run full software like Docker,',
  },
  {
    index: 14,
    start: 46.59,
    end: 52.43,
    text: 'a browser or Xcode on their own screen without touching your mouse, focus or ports.',
  },
  {
    index: 15,
    start: 52.51,
    end: 57.07,
    text: 'Nothing inside can reach your host or local network, or turn Ravine off.',
  },
  {
    index: 16,
    start: 57.97,
    end: 63.33,
    text: 'Your real keys and tokens never enter the computer, so agents can\'t read or leak them.',
  },
  {
    index: 17,
    start: 63.81,
    end: 66.13,
    text: 'Inside, they see only placeholders.',
  },
  {
    index: 18,
    start: 66.53,
    end: 69.97,
    text: 'Ravine swaps in the real key outside for allowed hosts',
  },
  {
    index: 19,
    start: 70.05,
    end: 71.81,
    text: 'and scrubs replies on the way back.',
  },
  {
    index: 20,
    start: 72.21,
    end: 76.69,
    text: 'Rules and extensions inspect traffic crossing the boundary in both directions.',
  },
  {
    index: 21,
    start: 76.93,
    end: 80.69,
    text: 'Routine work runs uninterrupted, while rules block a host,',
  },
  {
    index: 22,
    start: 80.77,
    end: 83.89,
    text: 'take a checkpoint or hold a sensitive call for your approval.',
  },
  {
    index: 23,
    start: 84.29,
    end: 88.61,
    text: 'Extensions can also run checks in another computer or a disposable fork,',
  },
  {
    index: 24,
    start: 88.69,
    end: 91.65,
    text: 'like simulating a deploy or scanning a response.',
  },
  {
    index: 25,
    start: 92.61,
    end: 96.61,
    text: 'Every disk write and network call, including every model call,',
  },
  {
    index: 26,
    start: 96.77,
    end: 99.81,
    text: 'lands outside the VM as untamperable facts.',
  },
  {
    index: 27,
    start: 100.05,
    end: 101.97,
    text: 'Every run produces a receipt,',
  },
  {
    index: 28,
    start: 102.01,
    end: 104.85,
    text: 'and extensions can audit that record against the agent\'s',
  },
  {
    index: 29,
    start: 105.05,
    end: 107.25,
    text: 'summary to catch faked test passes,',
  },
  {
    index: 30,
    start: 107.33,
    end: 109.97,
    text: 'unmentioned logic changes or skipped edits.',
  },
  {
    index: 31,
    start: 110.9,
    end: 114.34,
    text: 'Ravine takes whole-computer checkpoints as agents work,',
  },
  {
    index: 32,
    start: 114.54,
    end: 118.66,
    text: 'covering files, packages and local databases that Git leaves out.',
  },
  {
    index: 33,
    start: 118.9,
    end: 123.06,
    text: 'Rewind any time, or fork a checkpoint into parallel runs,',
  },
  {
    index: 34,
    start: 123.18,
    end: 125.22,
    text: 'each scoped to its own secrets.',
  },
  {
    index: 35,
    start: 125.46,
    end: 130.9,
    text: 'Ravine\'s core is only these deterministic primitives, built for you to compose on top.',
  },
  {
    index: 36,
    start: 131.14,
    end: 134.18,
    text: 'Add extensions like spend budgets or request checks and',
  },
  {
    index: 37,
    start: 134.26,
    end: 136.7,
    text: 'replay them against past records first.',
  },
  {
    index: 38,
    start: 136.9,
    end: 142.46,
    text: 'Each extension runs code in its own isolated VM with its own rules and outside record.',
  },
  {
    index: 39,
    start: 142.66,
    end: 145.14,
    text: 'A scoped API lets them read the record,',
  },
  {
    index: 40,
    start: 145.26,
    end: 150.18,
    text: 'raise alerts and take protective actions like holding, pausing or denying calls.',
  },
  {
    index: 41,
    start: 150.42,
    end: 154.98,
    text: 'None can destroy state, and only you or your rules can grant access.',
  },
];

// Typographic stand-in used only where no 2D canvas exists (a test runner); browsers draw the sculpture.
function makeFallbackScene(host: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
  host.innerHTML = `
    <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:22px;padding:120px;text-align:center;">
      <div class="st-mono" style="font-size:20px;letter-spacing:0.12em;text-transform:uppercase;color:var(--st-muted);">${meta.title}</div>
      <div style="max-width:1180px;font-family:var(--sans);font-size:38px;line-height:1.35;color:var(--st-ink);">${meta.lines.map((l) => l.text).join(' ') || 'Ravine · Open source · Apache-2.0'}</div>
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
