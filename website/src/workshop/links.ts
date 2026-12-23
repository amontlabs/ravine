// The addresses on GitHub the Workshop links to. Proposals, their discussion and their votes happen there:
// the page itself reads and writes nothing on GitHub.
import { repoAddress, SUGGESTION_LABEL } from '../../../tools/workshop/model/index.js';
import type { Row } from './plan';

/** The repository's page on GitHub. */
export const REPO_URL = repoAddress();

/**
 * A new issue that carries the feature proposal label, whoever opens it: the label comes from the template
 * (.github/ISSUE_TEMPLATE/feature-proposal.md). A `labels` parameter only works for people who may label.
 */
export const PROPOSE_URL = `${REPO_URL}/issues/new?template=feature-proposal.md`;

/** The open feature proposals, where they are discussed and upvoted. */
export const PROPOSALS_URL = `${REPO_URL}/issues?q=${['is:issue', 'is:open', `label:${SUGGESTION_LABEL}`].map(encodeURIComponent).join('+')}`;

/** The plan's folder, for properties and decisions the page does not show. */
export const PLAN_URL = `${REPO_URL}/tree/main/plan`;

function entryFile(row: Row, extension: 'json' | 'md'): string {
  const folder = row.of === 'feature' ? 'features' : 'decisions';
  const dir = row.part ? `plan/${row.part}/${folder}` : `plan/${folder}`;
  return `${REPO_URL}/blob/main/${dir}/${row.id}.${extension}`;
}

/** An entry's file in the plan. */
export function entryGitHubUrl(row: Row): string {
  return entryFile(row, 'json');
}

/** An entry's notes in the plan, or null when it has none. */
export function entryNotesGitHubUrl(row: Row): string | null {
  return row.notes ? entryFile(row, 'md') : null;
}
