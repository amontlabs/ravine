// The plan's notes, a chunk of its own (`virtual:workshop-notes`) fetched the first time a reader opens any.
import { useCallback, useRef, useState } from 'react';
import type { Notes } from './plan';

/** Not asked for yet, on its way, here, or failed. */
export type NotesState = Notes | 'loading' | 'error' | undefined;

export interface NotesLoader {
  notes: NotesState;
  /** Starts the load once; a failed load is tried again on the next call. */
  wantNotes: () => void;
}

export function useNotes(load: () => Promise<Notes>): NotesLoader {
  const [notes, setNotes] = useState<NotesState>(undefined);
  const current = useRef(notes);
  current.current = notes;
  const wantNotes = useCallback(() => {
    const now = current.current;
    if (now === 'loading' || typeof now === 'object') return;
    current.current = 'loading';
    setNotes('loading');
    load().then(setNotes, () => setNotes('error'));
  }, [load]);
  return { notes, wantNotes };
}
