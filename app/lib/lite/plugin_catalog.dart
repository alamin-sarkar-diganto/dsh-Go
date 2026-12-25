/// Plugin Market catalog + Agentic Tool list (pure data, testable).
/// Skill packs are built-in prompt packs: installing one stores its
/// instructions as a plugin the agent follows — works offline, no
/// fake runtime claim. MCP entries run inside Ubuntu via npx when
/// enabled (agent launches them with run_linux_command); they need
/// Ubuntu + Node pack, said plainly in the UI.
class MarketEntry {
  const MarketEntry({
    required this.id,
    required this.name,
    required this.kind, // skill | mcp | tool
    required this.descBn,
    required this.descEn,
    this.prompt = '',
    this.command = '',
    this.source = 'built-in',
  });
  final String id;
  final String name;
  final String kind;
  final String descBn;
  final String descEn;
  final String prompt;
  final String command;
  final String source;
}

const marketCatalog = <MarketEntry>[
  MarketEntry(
    id: 'android-builder',
    name: 'Android Builder',
    kind: 'skill',
    descBn: 'Android app banano, Gradle/Actions build, APK check er niyom',
    descEn: 'Build Android apps, Gradle/Actions builds, APK validation rules',
    prompt:
        'You are an Android builder. Use Kotlin/Compose, minSdk 24, '
        'compileSdk 36. Build APKs only via GitHub Actions/Gradle, never '
        'manual-compile. Before delivering an APK verify package, version, '
        'launcher count, signing cert fingerprint (same sign always), '
        'zipalign and resources.arsc uncompressed. State honestly if the '
        'app was not launch-tested on a device.',
  ),
  MarketEntry(
    id: 'bug-hunter',
    name: 'Bug Hunter',
    kind: 'skill',
    descBn: 'Bug khuje root cause ber kore choto fix deya',
    descEn: 'Find bugs, prove root cause, smallest safe fix',
    prompt:
        'Hunt bugs like a human: reproduce first, read the actual error, '
        'find root cause, fix only the broken part (targeted fix, never '
        'rewrite everything), then verify with a test or run. Report '
        'evidence, never claim fixed without proof.',
  ),
  MarketEntry(
    id: 'ui-designer',
    name: 'UI Designer',
    kind: 'skill',
    descBn: 'Sundor clean UI design, liquid glass, animation niyom',
    descEn: 'Clean modern UI design, liquid glass, motion rules',
    prompt:
        'Design clean, human-crafted UI. No purple-neon AI look, no '
        'generic gradients/glassmorphism unless the user asks (liquid '
        'glass is a user-chosen theme). Show options before applying a '
        'visual change. Keep touch targets at least 44dp and bars '
        'horizontally scrollable instead of squeezing buttons.',
  ),
  MarketEntry(
    id: 'linux-sysadmin',
    name: 'Linux Sysadmin',
    kind: 'skill',
    descBn: 'Ubuntu terminal, apt package, compiler install help',
    descEn: 'Ubuntu terminal, apt packages, compiler installs',
    prompt:
        'You manage the Ubuntu (PRoot) environment with '
        'run_linux_command. Install packages with apt only after user '
        'approval in ask mode. Explain each command in simple Bangla. '
        'Remember: no root, no Docker/systemd, apt is slow on phone.',
  ),
  MarketEntry(
    id: 'github-helper',
    name: 'GitHub Helper',
    kind: 'skill',
    descBn: 'Repo, push, Actions build, release sajano',
    descEn: 'Repos, pushes, Actions builds, releases',
    prompt:
        'Help with GitHub: batch changes into one push, write clear '
        'commit messages, check Actions runs and read failure logs '
        'before retrying. Never expose tokens. Verify the remote head '
        'after pushing.',
  ),
  MarketEntry(
    id: 'apk-audit',
    name: 'APK Audit',
    kind: 'skill',
    descBn: 'APK khule vitore ki ache check kora, alternative banano',
    descEn: 'Inspect an APK and plan a clean-room alternative',
    source: 'alamin-sarkar-diganto/re-apk-audit-skill',
    prompt:
        'Audit APKs clean-room: package, version, SDK, permissions, '
        'exported components, native libs, signing. Treat untrusted '
        'APKs as hostile: bounded parsing, never execute them. Plan '
        'alternatives from observed behavior, never copy code/assets.',
  ),
  MarketEntry(
    id: 'mcp-filesystem',
    name: 'MCP Filesystem',
    kind: 'mcp',
    descBn: 'MCP diye Ubuntu workspace file pora/likha (Ubuntu + Node lagbe)',
    descEn: 'MCP filesystem access to the Ubuntu workspace (needs Ubuntu + Node)',
    command: 'npx -y @modelcontextprotocol/server-filesystem /root/workspace',
  ),
  MarketEntry(
    id: 'mcp-fetch',
    name: 'MCP Fetch',
    kind: 'mcp',
    descBn: 'MCP diye website fetch kore pora (Ubuntu + Node lagbe)',
    descEn: 'MCP web fetch (needs Ubuntu + Node)',
    command: 'npx -y @modelcontextprotocol/server-fetch',
  ),
  MarketEntry(
    id: 'mcp-github',
    name: 'MCP GitHub',
    kind: 'mcp',
    descBn: 'MCP diye GitHub repo/issue/PR (Ubuntu + Node + token lagbe)',
    descEn: 'MCP GitHub repos/issues/PRs (needs Ubuntu + Node + token)',
    command: 'npx -y @modelcontextprotocol/server-github',
  ),
  MarketEntry(
    id: 'mcp-memory',
    name: 'MCP Memory',
    kind: 'mcp',
    descBn: 'MCP knowledge-graph memory (Ubuntu + Node lagbe)',
    descEn: 'MCP knowledge-graph memory (needs Ubuntu + Node)',
    command: 'npx -y @modelcontextprotocol/server-memory',
  ),
];

/// Agentic tools the agent can call, grouped for the Agentic Tool tab.
/// (name, descBn, descEn, needsUbuntu)
const agenticTools = <(String, String, String, bool)>[
  ('read / write / edit', 'Project file pora, likha, edit', 'Read, write and edit project files', false),
  ('grep / find / ls', 'Code khuje ber kora', 'Search code and list files', false),
  ('zip_list / zip_extract / zip_export', 'Zip na khule list, extract, export', 'List, extract and export zip files', false),
  ('web_search / fetch_website', 'Internet search ar website pora', 'Internet search and website reading', false),
  ('github_push / build_apk', 'GitHub push ar Actions diye APK build', 'GitHub push and APK build via Actions', false),
  ('plugin_list / plugin_install', 'Plugin dekha ar install', 'List and install plugins', false),
  ('phone_control', 'Phone tap/swipe/type (permission lagbe)', 'Phone tap/swipe/type (needs permission)', false),
  ('run_linux_command', 'Ubuntu te real shell command', 'Real shell commands in Ubuntu', true),
  ('install_linux_pack', 'AI nije package/compiler namate parbe', 'Agent installs packages/compilers itself', true),
  ('OpenCode engine', 'Ubuntu-r vitore OpenCode agent', 'OpenCode agent inside Ubuntu', true),
  ('GGUF local model', 'Phone ei offline model (llama.cpp)', 'Offline local model on phone (llama.cpp)', true),
];
