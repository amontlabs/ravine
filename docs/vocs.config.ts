import { defineConfig } from 'vocs/config'

export default defineConfig({
  title: 'Ravine',
  titleTemplate: '%s – Ravine Docs',
  description: 'Rewindable, verifiable computers for AI agents. Product guide, walkthrough, full roadmap and reference.',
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
    { text: 'Try It Now', link: '/try-it-now', match: '/try-it-now' },
    { text: 'Roadmap', link: '/roadmap', match: '/roadmap' },
    { text: 'Backlog', link: '/backlog', match: '/backlog' },
    { text: 'CLI', link: '/reference/cli', match: '/reference' },
    { text: 'ravine.sh', link: 'https://ravine.sh', external: true },
  ],
  sidebar: [
    {
      text: 'Start',
      items: [
        { text: 'Overview', link: '/' },
        { text: 'Try It Now', link: '/try-it-now' },
        { text: 'Roadmap', link: '/roadmap' },
        { text: 'Full Feature Backlog', link: '/backlog' },
      ],
    },
    {
      text: 'The Product',
      items: [
        { text: 'Computers', link: '/product/computers' },
        { text: 'Code, Ports & Preview', link: '/product/code-and-ports' },
        { text: 'Network Rules & Asks', link: '/product/network-and-rules' },
        { text: 'Secrets & Sign-in', link: '/product/secrets-and-signin' },
        { text: 'Checkpoints, Restore & Forks', link: '/product/checkpoints-and-forks' },
        { text: 'Record & Receipts', link: '/product/record-and-receipts' },
        { text: 'Extensions', link: '/product/extensions' },
        { text: 'Remote Servers & Recipes', link: '/product/servers-and-recipes' },
      ],
    },
    {
      text: 'Reference & Internals',
      items: [
        { text: 'How It Works Under the Hood', link: '/internals/architecture' },
        { text: 'CLI Reference', link: '/reference/cli' },
        { text: 'Building From Source', link: '/getting-started' },
        { text: 'Using Docs with Agents', link: '/reference/agents' },
      ],
    },
  ],
})
