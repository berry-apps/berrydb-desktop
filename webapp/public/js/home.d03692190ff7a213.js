let exploded3D = true;
let activeEngineKey = 'postgres';
let activeWsTab = 'grid';
let aiCopilotOpen = true;
let aiOnDevice = true;
let activeLightboxIdx = 0;
let activeTourIdx = 0;

function syncThemeUI() {
  const dark = document.documentElement.classList.contains('dark');
  document.getElementById('themeLabel').textContent = dark ? 'Dark' : 'Light';
  document.getElementById('themeIcon').textContent = dark ? '◐' : '☀';
}

function toggleTheme() {
  const dark = document.documentElement.classList.toggle('dark');
  localStorage.setItem('berry_theme', dark ? 'dark' : 'light');
  syncThemeUI();
}

function toggleExplode() {
  exploded3D = !exploded3D;
  const shell = document.getElementById('studio3DShell');
  const leftC = document.getElementById('explodeLeftCard');
  const rightC = document.getElementById('explodeRightCard');
  document.getElementById('explodeState').textContent = exploded3D ? 'ON' : 'OFF';
  shell.classList.toggle('is-exploded', exploded3D);
  [leftC, rightC].forEach(c => {
    c.classList.toggle('opacity-0', !exploded3D);
    c.classList.toggle('pointer-events-none', !exploded3D);
  });
}

const HERO_SHOTS = [
  {
    src: '/public/images/workspace-history.png',
    winTitle: 'BerryDB — PostgreSQL · Schema History, Dependencies & Editor',
    cap: 'Schema history and table dependencies in split panes, above the SQL editor and its result'
  },
  {
    src: '/public/images/schema-diagram.png',
    winTitle: 'BerryDB — PostgreSQL · Schema Diagram',
    cap: 'A schema of 141 tables as a diagram, with keys, references and an overview map'
  },
  {
    src: '/public/images/Screenshot-FDADEF7C-75A2-479E-832F-386FA3974B33.png',
    winTitle: 'BerryDB — Streaming DataGrid · Transactional Inline Edit',
    cap: 'Virtualized AppKit NSTableView streaming populated rows with staged inline mutation commit controls'
  },
  {
    src: '/public/images/Screenshot-9E1F8A3F-0E70-4F56-90AD-E3B6CC9DA071.png',
    winTitle: 'BerryDB — Apple Intelligence On-Device Copilot & Separate RO Connection',
    cap: 'On-device macOS SQL generation with zero cloud egress and isolated read-only connection execution'
  }
];

function selectHeroShot(idx) {
  const s = HERO_SHOTS[idx];
  document.getElementById('heroShotImg').src = s.src;
  document.getElementById('heroWindowTitle').textContent = s.winTitle;
  document.getElementById('heroShotCaption').textContent = s.cap;
  document.querySelectorAll('.hero-tab').forEach((btn, i) => {
    btn.className = i === idx
      ? 'hero-tab px-3 py-1.5 rounded-lg font-semibold btn-primary cursor-pointer'
      : 'hero-tab px-3 py-1.5 rounded-lg s-card t-secondary hover:t-primary cursor-pointer';
  });
}

const TOUR_DATA = [
  {
    src: '/public/images/workspace-history.png',
    tag: 'Split Panes',
    title: 'Schema History, Dependencies & SQL Editor',
    summary: 'The objects of the schema on the left, its recorded changes beside the dependencies of a table, and the SQL editor with its result below.',
    pins: [
      { x: '6%', y: '26%', title: 'Objects', desc: 'The tables, views and functions of the open database, with a filter.' },
      { x: '21%', y: '24%', title: 'Schema History', desc: 'Each change of the schema that BerryDB found, with the tables, columns and foreign keys it touched.' },
      { x: '62%', y: '34%', title: 'Graph Explorer', desc: 'What a table depends on, what depends on it, and its constraints.' },
      { x: '31%', y: '62%', title: 'SQL Editor', desc: 'Native AppKit editor with ⌘↩ run, ⌘E EXPLAIN, formatting, and 1,000-row cap.' },
      { x: '44%', y: '78%', title: 'Results', desc: 'The rows of the statement, with export and charts in the same bar.' }
    ]
  },
  {
    src: '/public/images/Screenshot-C07EBF19-E582-4E57-AC61-7B020C5921B5.png',
    tag: 'DDL Inspector',
    title: 'Schema & Index Designer',
    summary: 'Edit Table lists columns with their types, nullability and defaults, plus indexes and foreign keys; Show DDL shows the CREATE statement.',
    pins: [
      { x: '34%', y: '28%', title: 'Columns & Constraints', desc: 'Inspect primary keys, UUID defaults, custom enums, and JSONB payload columns.' },
      { x: '52%', y: '68%', title: 'Indexes', desc: 'Each index by name, its columns, and whether it is unique.' }
    ]
  },
  {
    src: '/public/images/Screenshot-MCP-Agents.png',
    tag: 'berrydb-mcp Settings',
    title: 'AI Agents Project & Live Reads Controls',
    summary: 'Grant Claude Code, Codex, and Antigravity access per connection with read-only TX enforcement, time-bound expiry, and keyed activity logs.',
    pins: [
      { x: '50%', y: '34%', title: 'Per-Connection Opt-In Policy', desc: 'Strict read-only transaction enforcement and partition-key DynamoDB scoping.' },
      { x: '50%', y: '66%', title: 'Keyed HMAC Recent Activity', desc: 'Inspect newest 100 agent calls locally without storing raw query strings or rows.' }
    ]
  }
];

function selectTourTab(idx) {
  activeTourIdx = idx;
  const d = TOUR_DATA[idx];
  document.getElementById('tourImg').src = d.src;
  document.getElementById('tourMetaTag').textContent = d.tag;
  document.getElementById('tourTitle').textContent = d.title;
  document.getElementById('tourSummary').textContent = d.summary;

  document.querySelectorAll('.tour-tab').forEach((btn, i) => {
    btn.className = i === idx
      ? 'tour-tab px-3.5 py-2 rounded-xl text-xs font-semibold btn-primary cursor-pointer'
      : 'tour-tab px-3.5 py-2 rounded-xl text-xs s-card t-secondary hover:t-primary cursor-pointer';
  });

  document.getElementById('tourPinsContainer').innerHTML = d.pins.map((p, i) => `
    <button type="button" data-click="highlightTourPin" data-arg="${i}" id="tPin-${i}" style="left:${p.x};top:${p.y};transform:translate(-50%,-50%)"
      class="hotspot-pin absolute cursor-pointer ${i === 0 ? 'is-active' : ''}">${i + 1}</button>
  `).join('');

  document.getElementById('tourPinList').innerHTML = d.pins.map((p, i) => `
    <button type="button" data-click="highlightTourPin" data-arg="${i}" id="tItem-${i}"
      class="w-full text-left p-2.5 rounded-xl transition cursor-pointer ${i === 0 ? 's-elevated border b-strong' : 'hover:s-elevated'}">
      <div class="flex items-center gap-2 text-xs font-bold t-primary">
        <span class="px-1.5 py-0.5 rounded badge-accent font-mono text-[10px]">${i + 1}</span>
        <span>${p.title}</span>
      </div>
      <p class="text-[11px] t-muted mt-1 leading-relaxed">${p.desc}</p>
    </button>
  `).join('');
}

function highlightTourPin(pinIdx) {
  document.querySelectorAll('.hotspot-pin').forEach((el, i) => el.classList.toggle('is-active', i === pinIdx));
  document.querySelectorAll('#tourPinList > button').forEach((el, i) => {
    el.className = `w-full text-left p-2.5 rounded-xl transition cursor-pointer ${i === pinIdx ? 's-elevated border b-strong' : 'hover:s-elevated'}`;
  });
}

const STUDIO_DATA = {
  postgres: {
    label: 'Northstar Staging · RO Connection',
    heading: 'public schema (12)',
    objects: ['orders (214k)', 'customers (38.4k)', 'order_items (642k)', 'payments (209k)', 'subscriptions (19.2k)'],
    sql: `SELECT o.order_id, c.account_tier, o.status, p.provider, (o.subtotal_cents / 100.0) AS usd\nFROM public.orders o\nJOIN public.customers c ON c.customer_id = o.customer_id\nJOIN public.payments p ON p.order_id = o.order_id\nORDER BY o.placed_at DESC LIMIT 1000;`,
    cols: ['order_id', 'account_tier', 'status', 'provider', 'usd'],
    rows: [
      ['ord_94821', 'enterprise', 'settled', 'stripe', '$1,480.00'],
      ['ord_94820', 'growth', 'settled', 'stripe', '$420.00'],
      ['ord_94819', 'enterprise', 'fulfilled', 'adyen', '$2,960.00'],
      ['ord_94818', 'pro', 'settled', 'stripe', '$190.00'],
      ['ord_94817', 'growth', 'fulfilled', 'adyen', '$640.00']
    ],
    ddl: `CREATE TABLE public.orders (\n  order_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),\n  customer_id uuid NOT NULL REFERENCES public.customers(customer_id),\n  status order_status_enum NOT NULL DEFAULT 'pending',\n  subtotal_cents integer NOT NULL,\n  placed_at timestamptz NOT NULL DEFAULT now()\n);`
  },
  dynamodb: {
    label: 'Catalog DynamoDB · AWS SigV4',
    heading: 'DynamoDB Tables',
    objects: ['commerce_catalog', 'checkout_sessions', 'webhook_deliveries'],
    sql: `-- PartiQL / Query on partition key (Scan disallowed by MCP live read guard)\nSELECT sku, region, stock_count, price_cents\nFROM commerce_catalog\nWHERE pk = 'TENANT#northstar' AND sk BEGINS_WITH 'SKU#PRO';`,
    cols: ['sku', 'region', 'stock_count', 'price_cents', 'pk'],
    rows: [
      ['SKU-PRO-01', 'us-west-2', '412', '10000', 'TENANT#northstar'],
      ['SKU-PRO-04', 'eu-central-1', '185', '8000', 'TENANT#northstar'],
      ['SKU-PRO-09', 'us-east-1', '920', '15000', 'TENANT#northstar']
    ],
    ddl: `{\n  "TableName": "commerce_catalog",\n  "KeySchema": [{ "AttributeName": "pk", "KeyType": "HASH" }, { "AttributeName": "sk", "KeyType": "RANGE" }],\n  "BillingMode": "PAY_PER_REQUEST"\n}`
  },
  redis: {
    label: 'Session Store · Valkey-Swift',
    heading: 'Keyspace · db0 (4,218)',
    objects: ['session:usr_88412 (HASH)', 'cart:ord_51902 (HASH)', 'events:checkout (STRM)', 'leaderboard:skus (ZSET)'],
    sql: `HGETALL session:usr_88412\nTTL session:usr_88412`,
    cols: ['field', 'value'],
    rows: [
      ['user_id', 'usr_88412'],
      ['account_tier', 'enterprise'],
      ['region', 'us-west-2'],
      ['mfa_verified', 'true']
    ],
    ddl: `# Key\nKey: session:usr_88412\nType: hash (4 fields)\nTTL: 1420 s`
  },
  mongodb: {
    label: 'Telemetry Store · MongoWireClient',
    heading: 'Collections',
    objects: ['checkout_events', 'merchant_configs', 'webhooks_dlq'],
    sql: `{\n  "find": "checkout_events",\n  "filter": { "tier": "enterprise", "status": "settled" },\n  "sort": { "ts": -1 },\n  "limit": 50\n}`,
    cols: ['_id', 'event_type', 'tier', 'latency_ms', 'region'],
    rows: [
      ['6738c1..f02', 'payment.captured', 'enterprise', '14.2', 'us-west-2'],
      ['6738c0..91b', 'invoice.finalized', 'enterprise', '8.7', 'eu-central-1'],
      ['6738bf..34a', 'order.fulfilled', 'enterprise', '11.4', 'ap-northeast-1']
    ],
    ddl: `{\n  "collection": "checkout_events",\n  "indexes": ["_id_", "tier_1_ts_-1"],\n  "replicaSet": "rs-staging-0"\n}`
  },
  qdrant: {
    label: 'Vector Search · Qdrant 1.10',
    heading: 'Collections',
    objects: ['product_docs (184k pts)', 'support_articles (42k pts)'],
    sql: `POST /collections/product_docs/points/search\n{\n  "limit": 3,\n  "with_payload": ["title", "category"]\n}`,
    cols: ['point_id', 'distance', 'dimensions', 'payload_title'],
    rows: [
      ['pt_90142', 'Cosine (0.941)', '1536', '{ "title": "PostgreSQL Read-Only TX Guide" }'],
      ['pt_90141', 'Cosine (0.918)', '1536', '{ "title": "SSH Jump Host Setup" }'],
      ['pt_90139', 'Cosine (0.892)', '1536', '{ "title": "MCP Live Reads Policy Rules" }']
    ],
    ddl: `{\n  "collection": "product_docs",\n  "vectors": { "size": 1536, "distance": "Cosine" },\n  "points_count": 184210\n}`
  }
};

function switchStudioEngine(key, btn) {
  activeEngineKey = key;
  document.querySelectorAll('.st-conn').forEach(b => {
    b.classList.remove('badge-accent', 'font-semibold');
    b.classList.add('t-secondary');
  });
  if (btn) {
    btn.classList.add('badge-accent', 'font-semibold');
    btn.classList.remove('t-secondary');
  }
  const d = STUDIO_DATA[key];
  document.getElementById('studioConnLabel').textContent = d.label;
  document.getElementById('studioSchemaHeading').textContent = d.heading;
  document.getElementById('studioObjectList').innerHTML = d.objects.map((o, i) => `
    <div class="px-2 py-1 rounded ${i === 0 ? 's-elevated t-primary font-semibold' : 't-secondary'}">${o}</div>
  `).join('');
  document.getElementById('studioSqlDisplay').textContent = d.sql;
  renderWorkspacePane();
}

function switchWorkspaceTab(tab) {
  activeWsTab = tab;
  ['grid', 'explain', 'ddl', 'history'].forEach(k => {
    const el = document.getElementById('wsTab-' + k);
    if (k === tab) { el.classList.add('badge-accent', 'font-semibold'); el.classList.remove('t-muted'); }
    else { el.classList.remove('badge-accent', 'font-semibold'); el.classList.add('t-muted'); }
  });
  renderWorkspacePane();
}

function renderWorkspacePane() {
  const container = document.getElementById('wsPaneContent');
  const d = STUDIO_DATA[activeEngineKey];
  if (activeWsTab === 'grid') {
    runStudioStream();
  } else if (activeWsTab === 'explain') {
    container.innerHTML = `
      <div class="p-4 space-y-2.5 font-mono text-xs">
        <div class="p-2.5 rounded-lg s-elevated"><span>▼ Limit  (cost=0.42..18.90 rows=1000 width=72)</span></div>
        <div class="ml-5 p-2.5 rounded-lg s-card"><span>▼ Hash Join  (cost=0.42..1204.11 rows=214000 width=72)</span></div>
        <div class="ml-10 p-2.5 rounded-lg s-card"><span>Index Scan Backward using orders_placed_idx on orders o</span></div>
        <div class="ml-10 p-2.5 rounded-lg s-card"><span>Hash  (cost=812.20..812.20 rows=38420 width=24)</span></div>
      </div>`;
    document.getElementById('studioStatusMsg').textContent = 'EXPLAIN plan · shown as a tree of the plan lines';
  } else if (activeWsTab === 'ddl') {
    container.innerHTML = `<pre class="p-4 text-xs font-mono t-primary leading-relaxed overflow-x-auto">${d.ddl}</pre>`;
    document.getElementById('studioStatusMsg').textContent = 'Schema & DDL inspector · read-only preview';
  } else {
    container.innerHTML = `
      <div class="divide-y b-subtle text-xs font-mono">
        <div class="p-3 flex justify-between"><span class="t-primary">SELECT o.order_id, c.account_tier FROM public.orders...</span><span class="t-emerald">1.8 ms · OK</span></div>
        <div class="p-3 flex justify-between"><span class="t-secondary">EXPLAIN SELECT order_id, status FROM public.orders ...</span><span class="t-accent">2.1 ms · OK</span></div>
        <div class="p-3 flex justify-between"><span class="t-secondary">SELECT COUNT(*) FROM public.payments WHERE status = 'settled'</span><span class="t-muted">4.9 ms · OK</span></div>
      </div>`;
    document.getElementById('studioStatusMsg').textContent = 'Query history · search by statement text';
  }
}

function runStudioStream() {
  if (activeWsTab !== 'grid') { switchWorkspaceTab('grid'); return; }
  const d = STUDIO_DATA[activeEngineKey];
  const container = document.getElementById('wsPaneContent');
  container.innerHTML = `
    <table class="w-full text-left font-mono text-[11px] tabular-nums">
      <thead class="border-b b-subtle t-muted" style="background-color: var(--bg-window-bar);">
        <tr>${d.cols.map(c => `<th class="py-1.5 px-3 font-medium">${c}</th>`).join('')}</tr>
      </thead>
      <tbody id="studioGridTbody" class="divide-y b-subtle t-primary"></tbody>
    </table>`;
  const tbody = document.getElementById('studioGridTbody');
  d.rows.forEach((row, idx) => {
    setTimeout(() => {
      const tr = document.createElement('tr');
      tr.className = 'row-stream hover:s-elevated cursor-cell';
      tr.ondblclick = () => {
        tr.style.backgroundColor = 'var(--amber-soft)';
        document.getElementById('studioStatusMsg').textContent = 'Staged 1 inline edit in transaction (Apply Changes / Discard)';
      };
      tr.innerHTML = row.map((v, i) => `<td class="py-2 px-3 whitespace-nowrap ${i === 0 ? 't-accent font-semibold' : ''}">${v}</td>`).join('');
      tbody.appendChild(tr);
      if (idx === d.rows.length - 1) {
        document.getElementById('studioStatusMsg').textContent = `Streamed ${d.rows.length} rows · 1.8 ms · bounded 1,000 max`;
      }
    }, idx * 70);
  });
}

function toggleStudioCopilot() {
  aiCopilotOpen = !aiCopilotOpen;
  document.getElementById('studioAiPane').classList.toggle('hidden', !aiCopilotOpen);
  const center = document.getElementById('studioCenterPane');
  center.classList.toggle('lg:col-span-6', aiCopilotOpen);
  center.classList.toggle('lg:col-span-9', !aiCopilotOpen);
}

function toggleAiOnDevice() {
  aiOnDevice = !aiOnDevice;
  const pill = document.getElementById('aiModePill');
  const note = document.getElementById('aiModeNote');
  if (aiOnDevice) {
    pill.className = 'px-2 py-0.5 rounded font-mono text-[10px] badge-emerald cursor-pointer';
    pill.textContent = 'On-Device (macOS 26)';
    note.textContent = "Apple Intelligence turns run locally — nothing is sent to BerryDB's cloud service.";
  } else {
    pill.className = 'px-2 py-0.5 rounded font-mono text-[10px] badge-accent cursor-pointer';
    pill.textContent = 'Cloud AI (Encrypted)';
    note.textContent = "Sends your question, the database type, your schema, what your open tabs show, recent queries, and up to 100 result rows per query.";
  }
}

function applyAiSuggestedQuery() {
  switchStudioEngine('postgres', document.querySelector('.st-conn'));
  document.getElementById('studioSqlDisplay').textContent =
    "EXPLAIN\nSELECT order_id, status, subtotal_cents FROM public.orders\nWHERE customer_id = 'cus_4019' ORDER BY placed_at DESC LIMIT 50;";
  switchWorkspaceTab('explain');
}

let mcpMode = 'live';
const MCP_PAYLOADS = {
  select: `{
  "tool": "berrydb_execute_read_query",
  "connection": "Northstar Commerce — Staging (PostgreSQL 16)",
  "guard": "SET TRANSACTION READ ONLY + helper read policy",
  "concurrency_slot": "1 / 4 active",
  "hidden_columns_redacted": ["tax_id_last4"],
  "execution_ms": 2.4,
  "rows": [
    { "order_id": "ord_94821", "account_tier": "enterprise", "status": "settled", "total_cents": 148000 }
  ],
  "audit": { "recent_activity_logged": true, "digest_mode": "keyed-hmac-sha256" }
}`,
  mutation: `{
  "tool": "berrydb_execute_read_query",
  "statement": "UPDATE public.orders SET status = 'refunded' WHERE order_id = 'ord_94821';",
  "status": "REJECTED_BY_READ_POLICY",
  "database_tx": "READ ONLY (mutations disallowed at helper policy & PostgreSQL protocol level)",
  "action_taken": "Zero statements reached server write lock; keyed digest recorded in Recent Activity."
}`,
  prod: `{
  "action": "Enable Live Reads (Connection: Primary Billing Replica · Production Label)",
  "status": "REFUSED",
  "reason": "Configured database role holds write privileges on a production-labeled connection.",
  "policy": "Provision a read-only database user (read replica recommended) and set an expiry window (1h, 8h, 24h, or 7d)."
}`,
  dynamo: `{
  "tool": "berrydb_dynamodb_query",
  "connection": "Catalog DynamoDB Staging (AWS SigV4)",
  "operation": "Query (Partition Key required · Scan permanently blocked)",
  "ssh_tunnel": "Disabled for DynamoDB live reads",
  "iam_recommended": ["dynamodb:ListTables (*)", "dynamodb:DescribeTable", "dynamodb:Query"],
  "items_returned": 3,
  "live_read_until": "2026-11-15T09:42:00Z"
}`
};

function setMcpTab(mode) {
  mcpMode = mode;
  const bLive = document.getElementById('mcpTab-live');
  const bCache = document.getElementById('mcpTab-cache');
  const badge = document.getElementById('mcpModeBadge');
  if (mode === 'live') {
    bLive.className = 'mcp-tab px-3.5 py-2 rounded-xl text-xs font-semibold btn-primary cursor-pointer';
    bCache.className = 'mcp-tab px-3.5 py-2 rounded-xl text-xs s-card t-secondary hover:t-primary cursor-pointer';
    badge.className = 'px-2 py-0.5 rounded badge-emerald font-semibold';
    badge.textContent = 'Live Reads: ON (Read-Only TX · 24h)';
    runMcpScenario('select');
  } else {
    bCache.className = 'mcp-tab px-3.5 py-2 rounded-xl text-xs font-semibold btn-primary cursor-pointer';
    bLive.className = 'mcp-tab px-3.5 py-2 rounded-xl text-xs s-card t-secondary hover:t-primary cursor-pointer';
    badge.className = 'px-2 py-0.5 rounded badge-accent font-semibold';
    badge.textContent = 'Schema Cache Only (Offline Local Store)';
    document.getElementById('mcpOutputPre').textContent = `{
  "tool": "berrydb_status",
  "state": "selected",
  "selected_by": "roots",
  "integrity": "verified",
  "live_reads": "disabled",
  "active_tools": [
    "berrydb_status", "berrydb_list_connections", "berrydb_get_schema",
    "berrydb_search_schema", "berrydb_graph_query", "berrydb_get_graph_stats",
    "berrydb_get_schema_changes", "berrydb_get_er_diagram"
  ],
  "note": "Schema tools open BerryDB's local store read-only and never touch live databases."
}`;
  }
}

function runMcpScenario(key) {
  if (mcpMode !== 'live') setMcpTab('live');
  document.getElementById('mcpOutputPre').textContent = MCP_PAYLOADS[key];
}

const ENGINES = [
  { cat: 'sql', name: 'PostgreSQL', proto: 'Pure Swift (PostgresNIO)', ssh: '✓ SSH Tunnel', edit: '✓ Primary Key', mcp: 'Schema + RO Live Read', desc: 'JSONB formatting, pg_cancel_backend cancellation, custom CA / client cert TLS.' },
  { cat: 'sql', name: 'MySQL & MariaDB', proto: 'Pure Swift (MySQLNIO)', ssh: '✓ SSH Tunnel', edit: '✓ Primary Key', mcp: 'Schema + RO Live Read', desc: 'caching_sha2_password (TLS), mysql_native_password, KILL QUERY cancellation.' },
  { cat: 'sql', name: 'SQLite 3', proto: 'Embedded libsqlite3', ssh: 'N/A (Local)', edit: '✓ Primary Key', mcp: 'Schema + query_only', desc: 'Zero-config local opening with Write-Ahead Logging (WAL) and schema graph cache.' },
  { cat: 'sql', name: 'libSQL', proto: 'Hrana 3 over HTTP(S)', ssh: 'No (TLS from URL)', edit: '✓ Primary Key', mcp: 'Schema Cache', desc: 'libSQL servers (sqld) over a libsql://, https:// or http:// URL. TLS follows the URL scheme; an auth token goes over plain http:// only to a loopback host.' },
  { cat: 'sql', name: 'SQL Server', proto: 'FreeTDS (libsybdb)', ssh: '✓ SSH Tunnel', edit: '✓ Primary Key', mcp: 'Schema Cache', desc: 'TDS protocol connectivity, T-SQL execution, table inspection, and procedures.' },
  { cat: 'doc', name: 'MongoDB', proto: 'Pure Swift (MongoWireClient)', ssh: '✓ SSH Tunnel', edit: '✓ JSON Editor', mcp: 'Client GUI Only', desc: 'Collection explorer, filter queries, JSON document editor, and Replica Set validation.' },
  { cat: 'doc', name: 'AWS DynamoDB', proto: 'REST + AWS SigV4', ssh: 'Local endpoint', edit: '✓ Item Editor', mcp: 'Schema + Query Only', desc: 'PartiQL syntax queries, item attributes inspector, and partition-key MCP Query tool.' },
  { cat: 'vec', name: 'Redis & Valkey', proto: 'Pure Swift (valkey-swift)', ssh: '✓ SSH Tunnel', edit: '✓ KV Editor', mcp: 'Client GUI Only', desc: 'Key browser with pattern scan and databases 0-15; TTL label per key; editors for hashes, lists, sets, sorted sets and streams.' },
  { cat: 'vec', name: 'Elasticsearch', proto: 'Native REST Client', ssh: '✓ SSH Tunnel', edit: '✓ JSON Edit', mcp: 'Client GUI Only', desc: 'Index browser, DSL search query execution, and document insert/edit/delete.' },
  { cat: 'vec', name: 'Qdrant', proto: 'Native REST Vector Client', ssh: '✓ SSH Tunnel', edit: '✓ Payload Edit', mcp: 'Client GUI Only', desc: 'Vector collection explorer, distance metrics (Cosine/Dot/Euclid), and point filters.' }
];

function filterEngineCat(cat, btn) {
  if (btn) {
    document.querySelectorAll('.eng-cat').forEach(b => b.className = 'eng-cat px-3 py-1.5 rounded-lg s-card t-secondary hover:t-primary cursor-pointer');
    btn.className = 'eng-cat px-3 py-1.5 rounded-lg font-semibold btn-primary cursor-pointer';
  }
  const list = cat === 'all' ? ENGINES : ENGINES.filter(e => e.cat === cat);
  document.getElementById('enginesGrid').innerHTML = list.map(e => `
    <div class="s-card spotlight rounded-2xl p-5 space-y-2.5">
      <div class="flex items-center justify-between gap-2">
        <h3 class="font-display font-bold text-base t-primary">${e.name}</h3>
        <span class="px-2 py-0.5 rounded font-mono text-[10px] badge-accent font-semibold">${e.cat.toUpperCase()}</span>
      </div>
      <div class="font-mono text-[11px] t-accent">${e.proto}</div>
      <p class="text-xs t-secondary leading-relaxed">${e.desc}</p>
    </div>
  `).join('');

  document.getElementById('enginesMatrixBody').innerHTML = ENGINES.map(e => `
    <tr>
      <td class="py-3 px-4 font-semibold t-primary">${e.name}</td>
      <td class="py-3 px-4 font-mono">${e.proto}</td>
      <td class="py-3 px-4">${e.ssh}</td>
      <td class="py-3 px-4 t-emerald font-medium">${e.edit}</td>
      <td class="py-3 px-4 font-mono">${e.mcp}</td>
    </tr>
  `).join('');
}

const GALLERY_ITEMS = [
  { cat: 'studio', src: '/public/images/workspace-history.png', tag: 'Workspace', title: 'History, Dependencies & Editor', desc: 'Schema history and table dependencies in split panes, above the SQL editor and its result.' },
  { cat: 'studio', src: '/public/images/schema-diagram.png', tag: 'Diagram', title: 'Schema Diagram', desc: 'Tables with their keys and references, with search, export and print.' },
  { cat: 'studio', src: '/public/images/Screenshot-FDADEF7C-75A2-479E-832F-386FA3974B33.png', tag: 'DataGrid', title: 'Streaming Grid & Inline Edit', desc: 'Virtualized NSTableView with staged transactional edits and WHERE bar.' },
  { cat: 'ai', src: '/public/images/Screenshot-9E1F8A3F-0E70-4F56-90AD-E3B6CC9DA071.png', tag: 'On-Device AI', title: 'Apple Intelligence SQL Copilot', desc: 'Free local SQL generation with zero cloud egress and isolated RO connection.' },
  { cat: 'ai', src: '/public/images/Screenshot-MCP-Agents.png', tag: 'MCP Settings', title: 'AI Agents & Live Reads Guard', desc: 'Per-connection RO policy, timed expiry windows, and keyed activity logs.' },
  { cat: 'studio', src: '/public/images/Screenshot-C07EBF19-E582-4E57-AC61-7B020C5921B5.png', tag: 'Schema DDL', title: 'Columns & Index Inspector', desc: 'Columns, primary and foreign keys, and each index with its columns.' },
  { cat: 'conn', src: '/public/images/Screenshot-F9B778A3-D0F0-4ECB-8935-5B7511BB6991.png', tag: 'Connection', title: 'Connection Sheet', desc: 'Server, credentials and an optional group, with TLS and SSH Tunnel tabs.' },
  { cat: 'conn', src: '/public/images/Screenshot-CAE594E6-3EAE-4CB7-87FF-EA2A34FF278E.png', tag: 'SSH', title: 'SSH Tunnel Tab', desc: 'SSH host, user, password or private key; the key passphrase is kept in the Keychain.' }
];

function filterGallery(cat, btn) {
  if (btn) {
    document.querySelectorAll('.gal-cat').forEach(b => b.className = 'gal-cat px-3 py-1.5 rounded-lg s-card t-secondary hover:t-primary cursor-pointer');
    btn.className = 'gal-cat px-3 py-1.5 rounded-lg font-semibold btn-primary cursor-pointer';
  }
  const list = cat === 'all' ? GALLERY_ITEMS : GALLERY_ITEMS.filter(g => g.cat === cat);
  document.getElementById('galleryGrid').innerHTML = list.map(g => {
    const idx = GALLERY_ITEMS.indexOf(g);
    return `
      <div data-click="openLightboxByIdx" data-arg="${idx}" class="s-card spotlight rounded-2xl overflow-hidden cursor-pointer hover:b-strong transition group flex flex-col">
        <div class="aspect-[16/10] bg-[#07090F] overflow-hidden border-b b-subtle relative">
          <img src="${g.src}" alt="${g.title}" class="w-full h-full object-cover object-top group-hover:scale-105 transition duration-500" loading="lazy" />
          <span class="absolute top-2.5 right-2.5 px-2 py-0.5 rounded font-mono text-[10px] badge-accent font-semibold backdrop-blur-md">${g.tag}</span>
        </div>
        <div class="p-4 space-y-1 flex-1">
          <h3 class="font-display font-bold text-sm t-primary">${g.title}</h3>
          <p class="text-[11px] t-secondary leading-relaxed">${g.desc}</p>
        </div>
      </div>`;
  }).join('');
}

function openLightbox(src, caption) {
  const found = GALLERY_ITEMS.findIndex(g => src.endsWith(g.src) || g.src === src);
  if (found >= 0) activeLightboxIdx = found;
  document.getElementById('lightboxImg').src = src;
  document.getElementById('lightboxCaption').textContent = caption || '';
  const m = document.getElementById('lightboxModal');
  m.classList.remove('hidden');
  m.classList.add('flex');
}
function openLightboxByIdx(idx) {
  activeLightboxIdx = idx;
  const g = GALLERY_ITEMS[idx];
  openLightbox(g.src, g.title + ' — ' + g.desc);
}
function stepLightbox(delta) {
  activeLightboxIdx = (activeLightboxIdx + delta + GALLERY_ITEMS.length) % GALLERY_ITEMS.length;
  openLightboxByIdx(activeLightboxIdx);
}
function closeLightbox() {
  const m = document.getElementById('lightboxModal');
  m.classList.add('hidden');
  m.classList.remove('flex');
}

const SHORTCUTS = [
  ['⌘↩', 'Execute Query', 'Run the selection, or every statement'],
  ['⌘K', 'Command Palette', 'Find a workspace action by name'],
  ['⌘E', 'Explain', 'Show the query plan as a text tree'],
  ['⌃⌘F', 'Format SQL', 'Normalize keywords and alignment'],
  ['⌘T', 'New Query Tab', 'Open new SQL editor workspace tab'],
  ['⌘P', 'Go to Table', 'Jump quickly to table or view'],
  ['⌘J', 'AI Copilot', 'Show or hide the AI assistant panel'],
  ['⇧⌘N', 'New Connection', 'Add database profile and Keychain secret'],
  ['⌘,', 'Settings', 'Shortcuts and AI Agents (MCP) projects'],
  ['⌘Y', 'Query History', 'Search past statements, open one in a tab']
];
document.getElementById('shortcutsGrid').innerHTML = SHORTCUTS.map((s, i) => `
  <button type="button" data-click="triggerKeycap" data-arg="${i}"
    class="keycap-3d rounded-xl p-4 text-left cursor-pointer">
    <div class="font-mono text-base font-bold t-accent mb-1">${s[0]}</div>
    <div class="font-bold text-xs t-primary">${s[1]}</div>
    <div class="text-[11px] t-muted mt-0.5">${s[2]}</div>
  </button>
`).join('');

function triggerKeycap(idx, el) {
  const [k, name, desc] = SHORTCUTS[idx];
  el.classList.add('is-down');
  setTimeout(() => el.classList.remove('is-down'), 150);
  document.getElementById('shortcutHud').innerHTML = `<span class="t-accent font-bold">${k}</span> <strong>${name}</strong> — ${desc}`;
}

function setInstallTab(tab, btn) {
  document.querySelectorAll('.inst-tab').forEach(b => b.className = 'inst-tab px-3 py-1.5 rounded-lg s-recessed t-secondary hover:t-primary cursor-pointer');
  btn.className = 'inst-tab px-3 py-1.5 rounded-lg font-semibold btn-primary cursor-pointer';
  document.querySelectorAll('.inst-panel').forEach(p => p.classList.toggle('hidden', p.id !== 'instPanel-' + tab));
}

function openCmdPalette() { const m = document.getElementById('cmdModal'); m.classList.remove('hidden'); m.classList.add('flex'); }
function closeCmdPalette() { const m = document.getElementById('cmdModal'); m.classList.add('hidden'); m.classList.remove('flex'); }
function runCmdJump(sel) { closeCmdPalette(); document.querySelector(sel)?.scrollIntoView({ behavior: 'smooth' }); }

// What each data-click name in the page, and in the markup built above, runs.
// Every argument arrives as text. One listener on the document also covers
// elements that are created later.
const CLICK_ACTIONS = {
  applyAiSuggestedQuery,
  closeCmdPalette,
  closeCmdPaletteBackdrop: (_, el, e) => { if (e.target === el) closeCmdPalette(); },
  closeLightbox,
  closeLightboxBackdrop: (_, el, e) => { if (e.target === el) closeLightbox(); },
  copyCmd,
  filterEngineCat,
  filterGallery,
  highlightTourPin: (idx) => highlightTourPin(Number(idx)),
  openCmdPalette,
  openHeroShot: () => openLightbox(document.getElementById('heroShotImg').src, document.getElementById('heroShotCaption').textContent),
  openLightbox: (src, el) => openLightbox(src, el.dataset.caption),
  openLightboxByIdx: (idx) => openLightboxByIdx(Number(idx)),
  runCmdJump,
  runMcpScenario,
  runStudioStream,
  selectHeroShot: (idx) => selectHeroShot(Number(idx)),
  selectTourTab: (idx) => selectTourTab(Number(idx)),
  setInstallTab,
  setMcpTab,
  stepLightbox: (delta) => stepLightbox(Number(delta)),
  switchStudioEngine,
  switchWorkspaceTab,
  toggleAiOnDevice,
  toggleExplode,
  toggleStudioCopilot,
  toggleTheme,
  triggerKeycap,
};
document.addEventListener('click', (e) => {
  const el = e.target.closest('[data-click]');
  if (el) CLICK_ACTIONS[el.dataset.click](el.dataset.arg, el, e);
});

document.addEventListener('keydown', (e) => {
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') { e.preventDefault(); openCmdPalette(); }
  if (e.key === 'Escape') { closeCmdPalette(); closeLightbox(); }
  if (!document.getElementById('lightboxModal').classList.contains('hidden')) {
    if (e.key === 'ArrowRight') stepLightbox(1);
    if (e.key === 'ArrowLeft') stepLightbox(-1);
  }
});

function copyCmd(txt, btn) {
  navigator.clipboard?.writeText(txt).catch(() => {});
  const tag = btn.querySelector('.copy-tag') || btn;
  const old = tag.textContent;
  tag.textContent = 'Copied!';
  setTimeout(() => tag.textContent = old, 1400);
}

if (window.gsap) {
  gsap.registerPlugin(ScrollTrigger);
  gsap.from('.hero-anim', { opacity: 0, y: 18, duration: 0.7, stagger: 0.09, ease: 'expo.out', clearProps: 'transform,opacity' });
  document.querySelectorAll('.reveal-block').forEach(sec => {
    gsap.from(sec, {
      opacity: 0, y: 24, duration: 0.65, ease: 'power3.out', clearProps: 'transform,opacity',
      scrollTrigger: { trigger: sec, start: 'top 90%', once: true }
    });
  });

  const shell = document.getElementById('studio3DShell');
  const qRx = gsap.quickTo(shell, 'rotationX', { duration: 0.45, ease: 'power3.out' });
  const qRy = gsap.quickTo(shell, 'rotationY', { duration: 0.45, ease: 'power3.out' });
  shell.addEventListener('mousemove', (e) => {
    const r = shell.getBoundingClientRect();
    const px = (e.clientX - r.left) / r.width;
    const py = (e.clientY - r.top) / r.height;
    qRx((0.5 - py) * 2.8);
    qRy((px - 0.5) * 2.8);
  });
  shell.addEventListener('mouseleave', () => { qRx(0); qRy(0); });
}

document.addEventListener('mousemove', (e) => {
  document.querySelectorAll('.spotlight').forEach(card => {
    const r = card.getBoundingClientRect();
    card.style.setProperty('--mx', (e.clientX - r.left) + 'px');
    card.style.setProperty('--my', (e.clientY - r.top) + 'px');
  });
});

syncThemeUI();
selectHeroShot(0);
selectTourTab(0);
switchStudioEngine('postgres', document.querySelector('.st-conn'));
setMcpTab('live');
runMcpScenario('select');
filterEngineCat('all');
filterGallery('all');
if (window.ScrollTrigger) ScrollTrigger.refresh();
