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
      end: 18.5,
      duration: 18.5,
      lines: [
        {
          index: 0,
          text: 'Users approve 97% of agent permission prompts, then turn them off. Prompt instructions rely on self-policing, classifiers get tricked and same-machine hooks break.',
          start: 0.15,
          end: 11.75,
          localStart: 0.15,
          localEnd: 11.75,
          duration: 11.6,
        },
        {
          index: 1,
          text: 'Plain VMs still keep keys inside, leave outbound calls unchecked and give you only the agent\'s word.',
          start: 11.99,
          end: 18.15,
          localStart: 11.99,
          localEnd: 18.15,
          duration: 6.16,
        },
      ],
    },
    {
      index: 1,
      id: 'flip',
      title: 'Control outside the VM',
      start: 18.5,
      end: 32.42,
      duration: 13.92,
      lines: [
        {
          index: 0,
          text: 'With Ravine, control lives outside the VM.',
          start: 18.68,
          end: 21.8,
          localStart: 0.18,
          localEnd: 3.3,
          duration: 3.12,
        },
        {
          index: 1,
          text: 'Agents get isolated macOS or Linux computers with sudo and their own screen. Nothing inside can reach your host or local network, or turn Ravine off.',
          start: 22.2,
          end: 32.04,
          localStart: 3.7,
          localEnd: 13.54,
          duration: 9.84,
        },
      ],
    },
    {
      index: 2,
      id: 'edge',
      title: 'Secrets, rules and outside record',
      start: 32.42,
      end: 48.58,
      duration: 16.16,
      lines: [
        {
          index: 0,
          text: 'Real keys never enter. Inside, agents see only placeholders, swapped outside for allowed hosts.',
          start: 32.6,
          end: 39.76,
          localStart: 0.18,
          localEnd: 7.34,
          duration: 7.16,
        },
        {
          index: 1,
          text: 'Rules and extensions inspect traffic both ways. Disk writes and network calls are logged outside the VM as untamperable facts.',
          start: 39.96,
          end: 48.2,
          localStart: 7.54,
          localEnd: 15.78,
          duration: 8.24,
        },
      ],
    },
    {
      index: 3,
      id: 'scale',
      title: 'Rewind, forks and extensions',
      start: 48.58,
      end: 62.38,
      duration: 13.8,
      lines: [
        {
          index: 0,
          text: 'Rewind a whole computer any time, or fork parallel runs scoped to their own secrets.',
          start: 48.76,
          end: 55.2,
          localStart: 0.18,
          localEnd: 6.62,
          duration: 6.44,
        },
        {
          index: 1,
          text: 'Build isolated extensions on deterministic primitives, where only you or your rules can grant access.',
          start: 55.4,
          end: 62.04,
          localStart: 6.82,
          localEnd: 13.46,
          duration: 6.64,
        },
      ],
    },
    {
      index: 4,
      id: 'close',
      title: 'Ravine',
      start: 62.38,
      end: 65.88,
      duration: 3.5,
      lines: [],
    },
  ],
  totalDuration: 65.88,
  audioDuration: 66.33,
};

export const ANNOUNCEMENT_SUBTITLES: SubtitleCue[] = [
  {
    index: 1,
    start: 0.15,
    end: 5.35,
    text: 'Users approve 97% of agent permission prompts, then turn them off.',
  },
  {
    index: 2,
    start: 5.59,
    end: 8.31,
    text: 'Prompt instructions rely on self-policing,',
  },
  {
    index: 3,
    start: 8.39,
    end: 11.75,
    text: 'classifiers get tricked and same-machine hooks break.',
  },
  {
    index: 4,
    start: 11.99,
    end: 14.39,
    text: 'Plain VMs still keep keys inside,',
  },
  {
    index: 5,
    start: 14.51,
    end: 18.15,
    text: 'leave outbound calls unchecked and give you only the agent\'s word.',
  },
  {
    index: 6,
    start: 18.68,
    end: 21.8,
    text: 'With Ravine, control lives outside the VM.',
  },
  {
    index: 7,
    start: 22.2,
    end: 27.4,
    text: 'Agents get isolated macOS or Linux computers with sudo and their own screen.',
  },
  {
    index: 8,
    start: 27.56,
    end: 32.04,
    text: 'Nothing inside can reach your host or local network, or turn Ravine off.',
  },
  {
    index: 9,
    start: 32.6,
    end: 34.52,
    text: 'Real keys never enter.',
  },
  {
    index: 10,
    start: 34.76,
    end: 39.76,
    text: 'Inside, agents see only placeholders, swapped outside for allowed hosts.',
  },
  {
    index: 11,
    start: 39.96,
    end: 43.16,
    text: 'Rules and extensions inspect traffic both ways.',
  },
  {
    index: 12,
    start: 43.24,
    end: 48.2,
    text: 'Disk writes and network calls are logged outside the VM as untamperable facts.',
  },
  {
    index: 13,
    start: 48.76,
    end: 55.2,
    text: 'Rewind a whole computer any time, or fork parallel runs scoped to their own secrets.',
  },
  {
    index: 14,
    start: 55.4,
    end: 58.76,
    text: 'Build isolated extensions on deterministic primitives,',
  },
  {
    index: 15,
    start: 58.84,
    end: 62.04,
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
