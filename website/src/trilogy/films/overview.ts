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
      end: 33.67,
      duration: 33.67,
      lines: [
        {
          index: 0,
          text: 'In Anthropic\'s study, human review caught only 13.6% of dangerous commands, until permission prompts lost meaning and got turned off. Prompt instructions rely on self-policing. Auto-mode classifiers guess what to allow and can still be tricked. Same-machine hooks break when the agent controls the system.',
          start: 0.3,
          end: 20.86,
          localStart: 0.3,
          localEnd: 20.86,
          duration: 20.56,
        },
        {
          index: 1,
          text: 'Agents need computers of their own, and a plain virtual machine isn\'t enough. Inside a plain VM, keys still live on disk, outbound calls leave unchecked and you only have the agent\'s word for what happened.',
          start: 21.06,
          end: 33.02,
          localStart: 21.06,
          localEnd: 33.02,
          duration: 11.96,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control outside the VM',
      start: 33.67,
      end: 59.21,
      duration: 25.54,
      lines: [
        {
          index: 0,
          text: 'With Ravine, control lives outside the VM.',
          start: 33.95,
          end: 37.15,
          localStart: 0.28,
          localEnd: 3.48,
          duration: 3.2,
        },
        {
          index: 1,
          text: 'Keep the agents and editors you already use, while each agent gets an isolated macOS or Linux computer on your machine. Inside, they have sudo and run full software like Docker, a browser or Xcode on their own screen without touching your mouse, focus or ports. Nothing inside can reach your host or local network, or turn Ravine off.',
          start: 37.39,
          end: 58.59,
          localStart: 3.72,
          localEnd: 24.92,
          duration: 21.2,
        },
      ],
    },
    {
      index: 2,
      id: 'boundary',
      title: 'Rules and secrets',
      start: 59.21,
      end: 93.85,
      duration: 34.64,
      lines: [
        {
          index: 0,
          text: 'Your real keys and tokens never enter the computer, so agents can\'t read or leak them. Inside, they see only placeholders. Ravine swaps in the real key outside for allowed hosts and scrubs replies on the way back.',
          start: 59.49,
          end: 73.53,
          localStart: 0.28,
          localEnd: 14.32,
          duration: 14.04,
        },
        {
          index: 1,
          text: 'Rules and extensions inspect traffic crossing the boundary in both directions. Routine work runs uninterrupted, while rules block a host, take a checkpoint or hold a sensitive call for your approval. Extensions can also run checks in another computer or a disposable fork, like simulating a deploy or scanning a response.',
          start: 73.73,
          end: 93.17,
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
      start: 93.85,
      end: 112.06,
      duration: 18.21,
      lines: [
        {
          index: 0,
          text: 'Every disk write and network call, including every model call, lands outside the VM as untamperable facts. Every run produces a receipt, and extensions can audit that record against the agent\'s summary to catch faked test passes, unmentioned logic changes or skipped edits.',
          start: 94.13,
          end: 111.41,
          localStart: 0.28,
          localEnd: 17.56,
          duration: 17.28,
        },
      ],
    },
    {
      index: 4,
      id: 'scale',
      title: 'Rewind, forks and extensions',
      start: 112.06,
      end: 156.45,
      duration: 44.39,
      lines: [
        {
          index: 0,
          text: 'Ravine takes whole-computer checkpoints as agents work, covering files, packages and local databases that Git leaves out. Rewind any time, or fork a checkpoint into parallel runs, each scoped to its own secrets.',
          start: 112.34,
          end: 126.34,
          localStart: 0.28,
          localEnd: 14.28,
          duration: 14,
        },
        {
          index: 1,
          text: 'Ravine\'s core is only these deterministic primitives, built for you to compose on top. Add extensions like spend budgets or request checks and replay them against past records first. Each extension runs code in its own isolated VM with its own rules and outside record. A scoped API lets them read the record, raise alerts and take protective actions like holding, pausing or denying calls. None can destroy state, and only you or your rules can grant access.',
          start: 126.58,
          end: 155.78,
          localStart: 14.52,
          localEnd: 43.72,
          duration: 29.2,
        },
      ],
    },
    {
      index: 5,
      id: 'close',
      title: 'End',
      start: 156.45,
      end: 160.45,
      duration: 4,
      lines: [],
    },
  ],
  totalDuration: 160.45,
  audioDuration: 160.9,
};

export const OVERVIEW_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.3,
    end: 6.3,
    text: 'In Anthropic\'s study, human review caught only 13.6% of dangerous commands,',
  },
  {
    index: 2,
    start: 6.46,
    end: 9.82,
    text: 'until permission prompts lost meaning and got turned off.',
  },
  {
    index: 3,
    start: 9.98,
    end: 12.94,
    text: 'Prompt instructions rely on self-policing.',
  },
  {
    index: 4,
    start: 13.06,
    end: 17.18,
    text: 'Auto-mode classifiers guess what to allow and can still be tricked.',
  },
  {
    index: 5,
    start: 17.3,
    end: 20.86,
    text: 'Same-machine hooks break when the agent controls the system.',
  },
  {
    index: 6,
    start: 21.06,
    end: 25.5,
    text: 'Agents need computers of their own, and a plain virtual machine isn\'t enough.',
  },
  {
    index: 7,
    start: 25.7,
    end: 28.62,
    text: 'Inside a plain VM, keys still live on disk,',
  },
  {
    index: 8,
    start: 28.7,
    end: 33.02,
    text: 'outbound calls leave unchecked and you only have the agent\'s word for what happened.',
  },
  {
    index: 9,
    start: 33.95,
    end: 37.15,
    text: 'With Ravine, control lives outside the VM.',
  },
  {
    index: 10,
    start: 37.39,
    end: 39.87,
    text: 'Keep the agents and editors you already use,',
  },
  {
    index: 11,
    start: 39.99,
    end: 44.51,
    text: 'while each agent gets an isolated macOS or Linux computer on your machine.',
  },
  {
    index: 12,
    start: 44.75,
    end: 48.35,
    text: 'Inside, they have sudo and run full software like Docker,',
  },
  {
    index: 13,
    start: 48.39,
    end: 53.95,
    text: 'a browser or Xcode on their own screen without touching your mouse, focus or ports.',
  },
  {
    index: 14,
    start: 54.19,
    end: 58.59,
    text: 'Nothing inside can reach your host or local network, or turn Ravine off.',
  },
  {
    index: 15,
    start: 59.49,
    end: 65.01,
    text: 'Your real keys and tokens never enter the computer, so agents can\'t read or leak them.',
  },
  {
    index: 16,
    start: 65.25,
    end: 67.57,
    text: 'Inside, they see only placeholders.',
  },
  {
    index: 17,
    start: 67.97,
    end: 71.33,
    text: 'Ravine swaps in the real key outside for allowed hosts',
  },
  {
    index: 18,
    start: 71.49,
    end: 73.53,
    text: 'and scrubs replies on the way back.',
  },
  {
    index: 19,
    start: 73.73,
    end: 78.17,
    text: 'Rules and extensions inspect traffic crossing the boundary in both directions.',
  },
  {
    index: 20,
    start: 78.37,
    end: 82.21,
    text: 'Routine work runs uninterrupted, while rules block a host,',
  },
  {
    index: 21,
    start: 82.29,
    end: 85.53,
    text: 'take a checkpoint or hold a sensitive call for your approval.',
  },
  {
    index: 22,
    start: 85.73,
    end: 90.13,
    text: 'Extensions can also run checks in another computer or a disposable fork,',
  },
  {
    index: 23,
    start: 90.25,
    end: 93.17,
    text: 'like simulating a deploy or scanning a response.',
  },
  {
    index: 24,
    start: 94.13,
    end: 98.05,
    text: 'Every disk write and network call, including every model call,',
  },
  {
    index: 25,
    start: 98.13,
    end: 101.41,
    text: 'lands outside the VM as untamperable facts.',
  },
  {
    index: 26,
    start: 101.65,
    end: 103.57,
    text: 'Every run produces a receipt,',
  },
  {
    index: 27,
    start: 103.61,
    end: 106.45,
    text: 'and extensions can audit that record against the agent\'s',
  },
  {
    index: 28,
    start: 106.65,
    end: 108.77,
    text: 'summary to catch faked test passes,',
  },
  {
    index: 29,
    start: 108.89,
    end: 111.41,
    text: 'unmentioned logic changes or skipped edits.',
  },
  {
    index: 30,
    start: 112.34,
    end: 115.78,
    text: 'Ravine takes whole-computer checkpoints as agents work,',
  },
  {
    index: 31,
    start: 115.86,
    end: 120.02,
    text: 'covering files, packages and local databases that Git leaves out.',
  },
  {
    index: 32,
    start: 120.26,
    end: 124.18,
    text: 'Rewind any time, or fork a checkpoint into parallel runs,',
  },
  {
    index: 33,
    start: 124.3,
    end: 126.34,
    text: 'each scoped to its own secrets.',
  },
  {
    index: 34,
    start: 126.58,
    end: 131.7,
    text: 'Ravine\'s core is only these deterministic primitives, built for you to compose on top.',
  },
  {
    index: 35,
    start: 132.1,
    end: 135.14,
    text: 'Add extensions like spend budgets or request checks and',
  },
  {
    index: 36,
    start: 135.22,
    end: 137.62,
    text: 'replay them against past records first.',
  },
  {
    index: 37,
    start: 137.86,
    end: 143.42,
    text: 'Each extension runs code in its own isolated VM with its own rules and outside record.',
  },
  {
    index: 38,
    start: 143.62,
    end: 146.1,
    text: 'A scoped API lets them read the record,',
  },
  {
    index: 39,
    start: 146.22,
    end: 151.06,
    text: 'raise alerts and take protective actions like holding, pausing or denying calls.',
  },
  {
    index: 40,
    start: 151.3,
    end: 155.78,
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
