import { defineConfig } from 'vocs/config'

export default defineConfig({
  title: 'Ravine',
  titleTemplate: '%s – Ravine Docs',
  description: 'Computers for agents, built on deterministic primitives.',
  baseUrl: process.env['DOCS_BASE_URL'] ?? 'https://docs.ravine.sh',
  basePath: process.env['BASE_PATH'] ?? '/',
  head: {
    base: false,
  },
  renderStrategy: 'partial-static',
  accentColor: 'light-dark(#c84f22, #f07647)',
  colorScheme: 'light dark',
  iconUrl: '/favicon.svg',
  logoUrl: {
    light: '/logo-light.svg',
    dark: '/logo-dark.svg',
  },
  checkDeadlinks: true,
  editLink: {
    link: 'https://github.com/amontlabs/ravine/edit/main/docs/src/pages/:path',
    text: 'Suggest changes to this page',
  },
  mcp: {
    enabled: true,
  },
  socials: [
    {
      icon: 'github',
      link: 'https://github.com/amontlabs/ravine',
    },
  ],
  topNav: [
    { text: 'Docs', link: '/', match: '/' },
    { text: 'CLI', link: '/reference/cli', match: '/reference' },
    { text: 'Workshop', link: 'https://ravine.sh/workshop', external: true },
    { text: 'ravine.sh', link: 'https://ravine.sh', external: true },
  ],
  sidebar: [
    {
      text: 'Introduction',
      items: [
        { text: 'Overview', link: '/' },
        { text: 'Getting Started', link: '/getting-started' },
      ],
    },
    {
      text: 'Primitives',
      items: [
        { text: 'Computers', link: '/primitives/computers' },
        { text: 'Outside Record', link: '/primitives/outside-record' },
        { text: 'Rules & Secrets', link: '/primitives/rules-and-secrets' },
        { text: 'Rewind & Forks', link: '/primitives/rewind-and-forks' },
        { text: 'Extensions', link: '/primitives/extensions' },
      ],
    },
    {
      text: 'Reference',
      items: [
        { text: 'CLI', link: '/reference/cli' },
        { text: 'Using Docs with Agents', link: '/reference/agents' },
      ],
    },
  ],
})
