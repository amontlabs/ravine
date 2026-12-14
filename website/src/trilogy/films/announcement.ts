import { createAnnouncementStage } from '../sculpture/announcement';
import type { FilmModule, SceneMeta, StageEngineApi, SubtitleCue, TimelineData } from '../types';

export const ANNOUNCEMENT_TIMELINE: TimelineData = {
  title: 'Ravine · Announcement',
  scenes: [
    {
      index: 0,
      id: 'hook',
      title: 'Why inside controls fail',
      start: 0,
      end: 21.78,
      duration: 21.78,
      lines: [
        {
          index: 0,
          text: 'In Anthropic\'s study, humans caught only 13.6% of dangerous agent commands, then turned permission prompts off. Prompt instructions rely on self-policing, classifiers get tricked and same-machine hooks break.',
          start: 0.15,
          end: 14.95,
          localStart: 0.15,
          localEnd: 14.95,
          duration: 14.8,
        },
        {
          index: 1,
          text: 'Plain VMs still keep keys inside, leave outbound calls unchecked and give you only the agent\'s word.',
          start: 15.19,
          end: 21.43,
          localStart: 15.19,
          localEnd: 21.43,
          duration: 6.24,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control outside the VM',
      start: 21.78,
      end: 35.86,
      duration: 14.08,
      lines: [
        {
          index: 0,
          text: 'With Ravine, control lives outside the VM.',
          start: 21.96,
          end: 25.24,
          localStart: 0.18,
          localEnd: 3.46,
          duration: 3.28,
        },
        {
          index: 1,
          text: 'Agents get isolated macOS or Linux computers with sudo and their own screen. Nothing inside can reach your host or local network, or turn Ravine off.',
          start: 25.48,
          end: 35.48,
          localStart: 3.7,
          localEnd: 13.7,
          duration: 10,
        },
      ],
    },
    {
      index: 2,
      id: 'edge',
      title: 'Secrets, rules and outside record',
      start: 35.86,
      end: 51.86,
      duration: 16,
      lines: [
        {
          index: 0,
          text: 'Real keys never enter. Inside, agents see only placeholders, swapped outside for allowed hosts.',
          start: 36.04,
          end: 43.2,
          localStart: 0.18,
          localEnd: 7.34,
          duration: 7.16,
        },
        {
          index: 1,
          text: 'Rules and extensions inspect traffic both ways. Disk writes and network calls are logged outside the VM as untamperable facts.',
          start: 43.4,
          end: 51.48,
          localStart: 7.54,
          localEnd: 15.62,
          duration: 8.08,
        },
      ],
    },
    {
      index: 3,
      id: 'scale',
      title: 'Rewind, forks and extensions',
      start: 51.86,
      end: 65.26,
      duration: 13.4,
      lines: [
        {
          index: 0,
          text: 'Rewind a whole computer any time, or fork parallel runs scoped to their own secrets.',
          start: 52.04,
          end: 58.12,
          localStart: 0.18,
          localEnd: 6.26,
          duration: 6.08,
        },
        {
          index: 1,
          text: 'Build isolated extensions on deterministic primitives, where only you or your rules can grant access.',
          start: 58.28,
          end: 64.92,
          localStart: 6.42,
          localEnd: 13.06,
          duration: 6.64,
        },
      ],
    },
    {
      index: 4,
      id: 'close',
      title: 'Ravine',
      start: 65.26,
      end: 68.76,
      duration: 3.5,
      lines: [],
    },
  ],
  totalDuration: 68.76,
  audioDuration: 69.21,
};

export const ANNOUNCEMENT_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.15,
    end: 6.15,
    text: 'In Anthropic\'s study, humans caught only 13.6% of dangerous agent commands,',
  },
  {
    index: 2,
    start: 6.23,
    end: 8.43,
    text: 'then turned permission prompts off.',
  },
  {
    index: 3,
    start: 8.71,
    end: 11.51,
    text: 'Prompt instructions rely on self-policing,',
  },
  {
    index: 4,
    start: 11.67,
    end: 14.95,
    text: 'classifiers get tricked and same-machine hooks break.',
  },
  {
    index: 5,
    start: 15.19,
    end: 17.59,
    text: 'Plain VMs still keep keys inside,',
  },
  {
    index: 6,
    start: 17.71,
    end: 21.43,
    text: 'leave outbound calls unchecked and give you only the agent\'s word.',
  },
  {
    index: 7,
    start: 21.96,
    end: 25.24,
    text: 'With Ravine, control lives outside the VM.',
  },
  {
    index: 8,
    start: 25.48,
    end: 30.68,
    text: 'Agents get isolated macOS or Linux computers with sudo and their own screen.',
  },
  {
    index: 9,
    start: 30.76,
    end: 35.48,
    text: 'Nothing inside can reach your host or local network, or turn Ravine off.',
  },
  {
    index: 10,
    start: 36.04,
    end: 37.8,
    text: 'Real keys never enter.',
  },
  {
    index: 11,
    start: 38.2,
    end: 43.2,
    text: 'Inside, agents see only placeholders, swapped outside for allowed hosts.',
  },
  {
    index: 12,
    start: 43.4,
    end: 46.44,
    text: 'Rules and extensions inspect traffic both ways.',
  },
  {
    index: 13,
    start: 46.6,
    end: 51.48,
    text: 'Disk writes and network calls are logged outside the VM as untamperable facts.',
  },
  {
    index: 14,
    start: 52.04,
    end: 58.12,
    text: 'Rewind a whole computer any time, or fork parallel runs scoped to their own secrets.',
  },
  {
    index: 15,
    start: 58.28,
    end: 61.56,
    text: 'Build isolated extensions on deterministic primitives,',
  },
  {
    index: 16,
    start: 61.64,
    end: 64.92,
    text: 'where only you or your rules can grant access.',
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

export const announcementFilm: FilmModule = {
  id: 'announcement',
  timeline: ANNOUNCEMENT_TIMELINE,
  subtitles: ANNOUNCEMENT_SUBTITLES,
  blueprint: false,
  xfade: 0.4,
  previewTime: 16.0,
  idleAnimated: true,
  createStage: createAnnouncementStage,
  poster(host: HTMLElement, E: StageEngineApi) {
    host.innerHTML = `
      <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:24px;">
        ${E.RAVINE_MARK(76)}
        <div class="st-mono" style="font-size:22px;letter-spacing:0.08em;text-transform:uppercase;color:var(--st-muted);">Ravine · Announcement</div>
      </div>
    `;
  },
  scenes: {
    hook: makeFallbackScene,
    flip: makeFallbackScene,
    edge: makeFallbackScene,
    scale: makeFallbackScene,
    close: makeFallbackScene,
  },
};
