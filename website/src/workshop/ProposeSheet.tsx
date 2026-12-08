// Accessible modal dialog for proposing a feature (`workshop:suggestion`) to GitHub issues.
import { useEffect, useRef } from 'react';
import type { FormEvent } from 'react';
import { loginUrl } from './api';
import type { Workshop } from './useWorkshop';

export const REOPEN_PROPOSE_KEY = 'ravine-workshop-reopen-propose';

const FOCUSABLE = 'a[href], button:not(:disabled), input:not(:disabled), textarea:not(:disabled), select:not(:disabled), [tabindex]:not([tabindex="-1"])';

export function ProposeSheet({
  onClose,
  onSubmitted,
  workshop,
  returnHash,
}: {
  onClose: () => void;
  onSubmitted: (issueNumber: number) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const sending = workshop.proposalsSending.length > 0;
  const canSend = Boolean(workshop.me) && workshop.liveOk && !sending;
  const repo = workshop.live.state?.repo ?? 'amontlabs/ravine';
  const dialogRef = useRef<HTMLElement | null>(null);
  const closeBtnRef = useRef<HTMLButtonElement | null>(null);
  const titleInputRef = useRef<HTMLInputElement | null>(null);
  const signInRef = useRef<HTMLAnchorElement | null>(null);
  const submittedRef = useRef(false);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  const mountedRef = useRef(false);

  // Capture trigger focus BEFORE moving focus inside the modal, trap Tab/Shift+Tab, lock document scroll, and restore focus on close.
  useEffect(() => {
    const prev = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    const prevHtmlOverflow = document.documentElement.style.overflow;
    const prevBodyOverflow = document.body.style.overflow;
    document.documentElement.style.overflow = 'hidden';
    document.body.style.overflow = 'hidden';

    if (workshop.me) titleInputRef.current?.focus({ preventScroll: true });
    else if (workshop.me === null) signInRef.current?.focus({ preventScroll: true });
    else closeBtnRef.current?.focus({ preventScroll: true });
    mountedRef.current = true;

    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        onCloseRef.current();
        return;
      }
      if (e.key !== 'Tab') return;
      const dlg = dialogRef.current;
      if (!dlg) return;
      const items = [...dlg.querySelectorAll<HTMLElement>(FOCUSABLE)].filter((el) => el.offsetParent !== null || el.getClientRects().length > 0);
      if (items.length === 0) {
        e.preventDefault();
        return;
      }
      const first = items[0];
      const last = items[items.length - 1];
      const active = document.activeElement;
      if (!dlg.contains(active)) {
        e.preventDefault();
        (e.shiftKey ? last : first).focus({ preventScroll: true });
      } else if (e.shiftKey && active === first) {
        e.preventDefault();
        last.focus({ preventScroll: true });
      } else if (!e.shiftKey && active === last) {
        e.preventDefault();
        first.focus({ preventScroll: true });
      }
    };

    window.addEventListener('keydown', onKey);
    return () => {
      mountedRef.current = false;
      window.removeEventListener('keydown', onKey);
      document.documentElement.style.overflow = prevHtmlOverflow;
      document.body.style.overflow = prevBodyOverflow;
      if (!submittedRef.current && prev && prev.isConnected) prev.focus({ preventScroll: true });
    };
  }, []);

  // Move focus if auth state finishes resolving while the dialog is already open.
  useEffect(() => {
    if (!mountedRef.current) return;
    const dlg = dialogRef.current;
    if (dlg && dlg.contains(document.activeElement) && document.activeElement?.tagName === 'TEXTAREA') return;
    if (workshop.me) titleInputRef.current?.focus({ preventScroll: true });
    else if (workshop.me === null) signInRef.current?.focus({ preventScroll: true });
  }, [workshop.me]);

  const submit = async (event: FormEvent) => {
    const number = await workshop.sendProposal('suggestion', event);
    if (number !== null) {
      submittedRef.current = true;
      onSubmitted(number);
    }
  };

  const rememberAndSignIn = () => {
    try {
      sessionStorage.setItem(REOPEN_PROPOSE_KEY, 'suggestion');
    } catch {
      // Storage is optional.
    }
  };

  return (
    <div
      className="ws-modal-backdrop"
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <section
        ref={dialogRef}
        className="ws-modal"
        role="dialog"
        aria-modal="true"
        aria-labelledby="ws-propose-heading"
      >
        <div className="ws-propose-top">
          <h2 id="ws-propose-heading" className="ws-propose-title">Propose a feature</h2>
          <button ref={closeBtnRef} type="button" className="ws-btn-soft" onClick={onClose}>Close</button>
        </div>

        {workshop.me === undefined ? (
          <div className="ws-propose-signin" role="status">
            <p className="ws-propose-note">Checking GitHub session…</p>
          </div>
        ) : workshop.me ? (
          <form className="ws-propose-form" onSubmit={(event) => void submit(event)}>
            <div className="ws-field-group">
              <label className="ws-field-label" htmlFor="ws-propose-title">Title</label>
              <input
                ref={titleInputRef}
                id="ws-propose-title"
                className="ws-field"
                name="title"
                required
                maxLength={120}
                value={workshop.proposeDraft.title}
                onChange={(event) => workshop.setProposeDraft((cur) => ({ ...cur, title: event.target.value }))}
                placeholder="Name the feature"
                disabled={!canSend}
              />
            </div>
            <div className="ws-field-group">
              <label className="ws-field-label" htmlFor="ws-propose-body">Details</label>
              <textarea
                id="ws-propose-body"
                className="ws-field"
                name="body"
                rows={3}
                maxLength={5000}
                value={workshop.proposeDraft.text}
                onChange={(event) => workshop.setProposeDraft((cur) => ({ ...cur, text: event.target.value }))}
                placeholder="What should it do, and why?"
                disabled={!canSend}
              />
            </div>
            <div className="ws-propose-foot">
              <span className="ws-hint">
                Opens a public GitHub issue in <code>{repo}</code>
              </span>
              <button type="submit" className="ws-btn-primary" disabled={!canSend || !workshop.proposeDraft.title.trim()}>
                {sending ? 'Submitting…' : 'Submit proposal'}
              </button>
            </div>
          </form>
        ) : (
          <div className="ws-propose-signin">
            <p className="ws-propose-note">
              Sign in with GitHub to open a public feature proposal in <code>{repo}</code>. You will return right here.
            </p>
            <a
              ref={signInRef}
              className="ws-btn-primary"
              href={loginUrl(returnHash)}
              onClick={rememberAndSignIn}
            >
              Sign in with GitHub
            </a>
          </div>
        )}
      </section>
    </div>
  );
}
