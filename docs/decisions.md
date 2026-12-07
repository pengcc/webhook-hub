# webhook-hub 决策记录（2026-11-15）

目标：作品集项目，也对应真实外包需求。展示 webhook 接收的签名校验、幂等去重、失败重试、入库，加一个只读看板。

## 已定

| 项 | 决定 |
|---|---|
| 后端 | Node + TypeScript，Fastify，`pg`（查询层见"待定"），zod，pino，vitest（集成测试连真实 Postgres） |
| 队列 | Postgres 自身（`FOR UPDATE SKIP LOCKED`），不用 Redis |
| 数据库 | Postgres，每个项目独立数据库和用户；看板 API 用只读角色 |
| 前端看板 | `pengcc/portfolio` 内的路由（如 `/demos/webhook-hub`），Cloudflare Pages，只调用只读 API，`VITE_API_BASE` 构建时注入 |
| 降级 | API 不通时显示构建时生成的静态快照，并标注 live API 暂不可用 |
| 后端部署 | Oracle VPS，Docker Compose（caddy / webhook-hub / postgres，均有 arm64 镜像） |
| 反向代理 | Caddy，HTTP-01 自动签证书，需放行 80/443（OCI Security List + 主机 iptables 都要改）；目前只服务一个主机名（`lab-2026.duckdns.org`）放在根路径，多个项目怎么共用同一个主机名见"待定" |
| 主机名 | 先用 DuckDNS 子域名（暂时可用即可），已注册 `lab-2026.duckdns.org`；将来换域名只改 Caddy 主机名和 `VITE_API_BASE` |
| 演示数据 | 先做模拟发送器（Shopify 格式，可制造错签名、重复、下游失败）；Shopify 开发商店是可选的锦上添花 |
| 数据标注 | 看板用 `source` 区分 `synthetic` / `shopify-dev`，不接真实客户数据 |
| 密钥 | 只放 VPS 的 `.env`，仓库只有 `.env.example` |

## 关键设计

- 签名：Shopify `X-Shopify-Hmac-Sha256`，对原始 body 做 HMAC-SHA256 再 base64，`timingSafeEqual` 比较；通用来源加时间戳窗口防重放。
- 幂等：`UNIQUE(source, event_id)` + `INSERT … ON CONFLICT DO NOTHING`，重复投递也返回 200。Shopify 的 `event_id` 取 `X-Shopify-Webhook-Id`（同一次投递的重试保持不变）；`X-Shopify-Event-Id` 只存入 `correlation_id`，不用于去重，因为同一商家操作触发多个订阅时它们共享该 ID，用它去重会丢事件。依据：Shopify 官方 "ignore duplicates" 文档（经搜索摘要核对，未逐字阅读原文）。
- 先落库再处理：验签、入库后立即 2xx，worker 异步处理。
- 重试：`attempts`、`next_attempt_at`、指数退避加抖动，超限转 `dead`。
- 看板 API：`GET /events`、`/events/:id`、`/stats`；限流；CORS 只允许 portfolio 的 Origin；重放按钮不放公网。
- Compose 布局（已定）：Caddy 和 Postgres 是 webhook-hub 与 DealWatch 共用的基础设施，VPS 上单独一个 `infra` compose，各项目 compose 只含自己的服务；`infra` 的配置放在本仓库的 `deploy/infra/` 下，等 DealWatch 加入时再决定是否拆出去。网络分两个：`edge`（Caddy 和各应用，Caddy 往应用转发）和 `db`（Postgres 和各应用，`internal`，无出站路由），Caddy 不在 `db` 上，面向互联网的容器够不到数据库（PR #5 的 review 指出原先的单一 `edge` 太平）。每个项目一个数据库和角色，并且要 `REVOKE CONNECT ON DATABASE ... FROM PUBLIC`：本地测试发现 PostgreSQL 默认允许任何角色连任何数据库，不撤销的话"每个项目独立数据库"在连接层并不成立。初始化脚本只在数据目录为空时运行一次，之后新增项目的库要手工创建，步骤和第一次初始化失败后的恢复办法写在 `deploy/README.md`。
- 代码到 VPS 的方式（已定）：在 VPS 上把本仓库克隆到 `/opt/webhook-hub`，`infra` 直接从 `deploy/infra/` 运行，真实 `.env` 放在同一目录（被 `.gitignore` 忽略，权限 600），不另存一份拷贝，所以 VPS 不会和仓库悄悄不一致；只跟 `main`，用 `git pull --ff-only` 更新。Caddyfile 是单文件挂载，改了之后要重建 Caddy 容器（这点是推断，未实测）。
- 应用 compose（已定，本地和 VPS 上都验证过，见下）：`deploy/webhook-hub/compose.yaml`，单个服务 `webhook-hub`（Caddyfile 转发的就是这个名字），加入外部网络 `edge` 和 `db`，不发布端口；镜像在 VPS 上用仓库的 `Dockerfile` 构建，不用镜像仓库，先求简单；`TRUST_PROXY=1`，数据库密码和 Shopify 密钥来自该目录下被忽略的 `.env`。`RATE_LIMIT_MAX` 在 `config.ts` 里默认 60，所以服务启动时限流是开着的；只有测试里直接调用 `buildApp` 且不传这个字段时才没有限流。compose 里显式写出它，只是为了让设置可见。镜像按提交打标签（`webhook-hub:<短 SHA>`，同时写入 revision 标签），上一个镜像留在本机，可以直接回滚；更新命令必须带 `SOURCE_REVISION`，不带时标签是 `unknown`。部署后用访问日志里的 `remoteAddress` 检查限流看到的是访客的真实地址，而不是 Caddy 的（README 的 First start 第 5 步）。本地用一次性的 `edge`/`db` 网络、临时 Postgres 和前置 Caddy 验证过：构建、健康检查、迁移、不发布端口，以及 63 个各带不同伪造 `X-Forwarded-For` 的请求仍然共用一个限流桶（60 次通过，之后 429）。这是本地 Caddy，不是生产的那个。2026-11-27 在 VPS 上验证：镜像在 arm64 上构建成功（约 27 秒），容器 healthy，迁移已应用，`/healthz`、`/events`、`/stats` 从外网访问均为 200 且证书有效，日志里的 `remoteAddress` 是访客的真实 IPv4 地址，所以 `TRUST_PROXY=1` 在生产 Caddy 之后生效；签名测试请求得到 accepted、duplicate、错误签名 401，worker 在 100 毫秒内处理完成。未验证：回滚和清理镜像的命令、IPv6 客户端（域名只有 A 记录，Docker 怎么传 IPv6 来源地址没测过）、重启后两个容器是否都自动恢复、256 MB 限制下的内存占用、真实的 Shopify 签名请求头。
- 可观察性：结构化日志、`/healthz`、简单 `/metrics`。
- 公网入口防护：`/webhooks/*` 限制 body 大小（如 1 MB）并限流，验签失败返回 401 且不落 payload。
- 网络暴露：只有 Caddy 监听 80/443；Postgres 和 Node 服务只在 Compose 内部网络，不映射宿主端口；SSH 保持仅密钥登录。
- 主机防火墙：OCI 的 Ubuntu 镜像用 `/etc/iptables/rules.v4`（netfilter-persistent），在已有 REJECT 规则之前插入 80/443 的 ACCEPT，不要另启 ufw 叠加。

## 已核实 / 未核实

- 已核实：OCI Cost Analysis 截至 2026-11-15 各项（Compute、Block Storage、Object Storage、VCN、Telemetry）均为 €0.00；账单数据约有 24 小时延迟。
- 已核实：`duckdns.org` 在 Public Suffix List 中，Let's Encrypt 限额按子域名独立计算；DuckDNS 官网当前可访问。`sslip.io` 不在该列表中，限额与其他用户共用，不作为首选。
- 已核实（2026-11-27）：在本 VPS 上起了 `infra`（Caddy + Postgres 17）。Caddy 先后从 Let's Encrypt staging 和正式环境为 `lab-2026.duckdns.org` 签发了证书（HTTP-01，日志里是多个地点的验证请求，说明 TCP 80 从公网可达）；从外网访问 `https://lab-2026.duckdns.org/` 证书校验通过，应用容器不存在时返回 502，`http://` 返回 308 跳转到 https；日志里出现过互联网扫描器经 HTTP/2 来的请求，说明 TCP 443 也可达。Postgres 初始化脚本只在首次启动运行一次，创建了 `webhook_hub` 角色和库并撤销了 PUBLIC 的 CONNECT，状态 `healthy`，没有发布端口。`deploy/README.md` 里克隆、staging 演练、启动和切换到正式环境的步骤在 VPS 上实际跑通；`.env` 一步实际是用 `openssl rand -hex 24` 生成的密码写入的，README 里写的 `-base64` 没在 VPS 上试过；切换时删掉 `.env` 里的 `ACME_CA` 再 `docker compose up -d`，只重建了 Caddy。
- 未核实：DuckDNS 长期稳定性（个人运营，无 SLA）；Shopify Partner / 开发商店当前条款（注册时以页面为准）；Shopify 真实投递的请求头是否与上述一致（目前只用本地签名请求测试过，要等开发商店或真实投递来验证）。
- 闲置回收：Always Free 的回收规则可能覆盖常驻的小服务，官方文档未确认 PAYG 是否豁免，不作保证。部署轻量服务本身不会让 CPU、网络、内存的第 95 百分位超过 20%，所以"尽快部署"不能当作防回收手段。缓解办法是整个环境写成 compose 加备份加 runbook，能在新实例上重建。

## 待定

- 查询层：目前骨架直接用 `pg` 加手写 SQL 迁移（`migrations/*.sql` 加极简迁移器）。是否引入 Drizzle（自带 drizzle-kit，招聘需求常见）或 Kysely，等写到只读 API 和 worker、查询变多时再定。
- 多个项目共用一个主机名时怎么分发：DuckDNS 的子域名只有一层，所以要么用路径前缀（`/webhook-hub/...`），要么每个项目各注册一个 DuckDNS 名字。现在只有 webhook-hub，放在根路径；等 DealWatch 加入时再定。（已定的 Compose 布局见"关键设计"。）

## Tooling 迁移（来自 badminton-club-app）

来源：`badminton-club-app` commit `0849b529`（2026-11-05），拷贝后在本仓库维护，不做同步。`agent-project-foundation-kit` 已弃用，不作为来源。

- 已迁移：`.repo-tools/scripts/` 下的 safety-guard（密钥扫描）及其依赖和测试、`.github/workflows/repository-safety.yml`、`biome.json`（去掉 Next/Tailwind 相关项）、`mise.toml`（Node 24、pnpm 11.26.0）、`.claude/settings.json`（最初照搬 badminton 的 deny `gh pr create/merge`，后改为：`gh pr create` 允许；`gh pr merge`、`git push`、`gh repo create` 每次询问；GitHub MCP 的 PR 创建和合并工具与自动合并开关仍禁止。2026-11-28：`AGENTS.md` Boundaries 去掉了「开 PR 前先问」，与这里的 `gh pr create` 允许对齐，并与 agent-home `core.md` 一致（push 和合并要批准，开 PR 不需要单独批准）；每个 PR 仍要 review，合并不静默。原因：badminton 的 deny 配套有自己的发布脚本，这里没有，deny 只会挡住唯一的路径）、精简版 `AGENTS.md` / `CLAUDE.md`。
- 已验证：`pnpm check` 通过；`pnpm test` 27 项通过。
- 部分验证：仓库已于 2026-11-15 创建（`pengcc/webhook-hub`，公开，MIT）并推送 `main`。`pnpm safety:guard` 在 `main` 上扫描 0 个文件；在 `feat/service-skeleton` 上第一次真实扫描（22 个文件）就拦下了 README、`compose.yaml`、测试辅助文件里带密码的数据库 URL（`credential-bearing-url`，均为本地开发的一次性值，但扫描器不区分，且该规则不识别 URL 里的占位符）。处理方式：不放宽扫描器，改为 URL 不含凭据、密码走 `PGPASSWORD`（`pg` 会读取它），修改后扫描通过。两个 CI 工作流已在 PR #1 上于 GitHub 的 Ubuntu 运行并通过（`Baseline quality`、`Typecheck, test, build`，经 API 读回均为 success）。
- `Dockerfile` 已在骨架里写好（多阶段、pnpm 缓存挂载、仅生产依赖、非 root `node` 用户、HEALTHCHECK），见下一节验证结果。
- 不迁移：IONOS / nginx / Mongo 相关部署与备份脚本、dev-session 和 local-production 脚本、分支和 worktree 清理、Task State / Project Memory / goal-mode、Next.js 和 TanStack 专用 skills。部署和备份思路（部署前检查、回滚、备份验证）在 Oracle + Caddy + Postgres 上重写。

## 骨架实现状态（PR #1，2026-11-15 已 squash 合并为 `6522e32`）

- 已实现：`GET /healthz`；`POST /webhooks/shopify`（先验签，失败返回 401 且不落库；缺投递头或 JSON 非法返回 400；入库幂等；body 上限 1 MiB）；`migrations/001_events.sql`（`events` 表，状态 `pending/processing/done/failed/dead`，`attempts`，`next_attempt_at`，唯一约束 `(source, event_id)`）；zod 环境变量校验（错误只报变量名）；日志脱敏签名头。
- 已验证：`pnpm typecheck` 和 `pnpm check` 通过；`pnpm test:service` 15 项通过，针对真实 Postgres 17，包括 10 个并发相同投递只落 1 行；变异检查：把验签改成恒为真、去掉唯一约束，相应测试都会失败，恢复后全部通过。Docker 镜像构建成功（arm64，约 374 MB，非 root）；容器连本地 Postgres 做了冒烟测试：合法签名 200 accepted、重复 200 duplicate、错误签名 401，库中只有 1 行。
- 数据库凭据约定：`DATABASE_URL` 不含密码，密码放 `PGPASSWORD`（VPS 的 `.env` 同理，见 `.env.example`）。已验证：容器用不含密码的 URL 加 `PGPASSWORD` 能连库并入库。
- 本地测试偶发 `ECONNREFUSED`（Postgres 容器不在运行）：2026-11-16 复现并确认一个原因：`docker compose --profile app down` 会连同 `postgres` 服务一起删除，而不只是停 `app`。测试依赖该容器，所以冒烟测试之后紧接着跑测试会失败；`pnpm db:up` 后全部通过。2026-11-15 那次是否同一原因没有证据，只能说这是一个已确认存在的机制。以后冒烟测试收尾用 `docker compose --profile app stop app`，不要用 `down`。
- 未实现（骨架当时）：worker、重试和死信（已在下一节完成）、只读 API、CORS、限流（目前只限制了 body 大小）、`/metrics`、DuckDNS 和 Caddy、VPS 部署。
- 未验证：在 Oracle ARM 主机上运行（本机 Mac 也是 arm64，但不是同一环境）；Shopify 真实投递。
- `main` 分支保护（2026-11-15 设置，已读回确认）：必须走 PR；必需检查 `Baseline quality` 和 `Typecheck, test, build`；禁止强推和删除；不要求审批（所需审批数 0）；`enforce_admins` 为 false，管理员可绕过，所以对仓库所有者本人并不强制。

## Worker、重试与死信（分支 `feat/worker-retries`，2026-11-16）

- 机制：`src/worker.ts` 的 `runOnce` 用 `FOR UPDATE SKIP LOCKED` 领取到期事件（`pending`/`failed` 且 `next_attempt_at` 已到，或卡在 `processing` 超过锁超时）；领取时 `attempts` 加 1，崩溃的那次也计入；重新领取时若 `attempts` 已超过上限，直接置 `dead` 且不再运行处理器（PR #2 review 发现：原先只在处理器抛错后才判断上限，崩溃循环的事件永远进不了死信）；处理成功置 `done`，可重试的失败置 `failed` 并按退避排期，达到 `WORKER_MAX_ATTEMPTS`（默认 12，退避总窗口约 1.2–2.4 小时）或抛出 `PermanentError` 则置 `dead`。单个处理器有超时（`WORKER_HANDLER_TIMEOUT_SECONDS`，默认 60，必须小于锁超时），超时按可重试失败处理，但无法取消仍在运行的处理器；回写结果失败不会被当成处理器失败，事件保持 `processing`，锁超时后重新处理（至少一次投递，处理器应当幂等）。worker 使用独立的 3 连接小连接池，不与 HTTP 争用连接。
- 退避：`src/backoff.ts`，指数增长（基数 5 秒，上限 1 小时）加 "equal jitter"（落在 [exp/2, exp]），避免重试扎堆，也不会几乎立即重试。
- 围栏：成功、重试、死信三个更新都带 `AND attempts = $n`。如果慢的 worker 在锁过期、事件被别的 worker 重新领取之后才返回，它的更新不会生效，不会覆盖新结果。
- 处理器：`src/handlers.ts` 目前只校验订单 payload（`orders/create`、`orders/updated` 需要 `id`），不符合的抛 `PermanentError` 直接进死信；没有注册处理器的 topic 标记为 `done`（不是错误，但也意味着这类事件被静默视为已处理，日志里有 `no handler, done`）。**没有做订单的业务投影，处理逻辑是占位**。
- 运行方式：同进程后台循环，`WORKER_ENABLED`（默认 true）、`WORKER_POLL_MS`、`WORKER_BATCH_SIZE`、`WORKER_MAX_ATTEMPTS`、`WORKER_LOCK_TIMEOUT_SECONDS`、`WORKER_HANDLER_TIMEOUT_SECONDS` 可调；关闭时先停 worker 再关 HTTP 和连接池。迁移 `002_worker_lock.sql` 增加 `locked_at` 列和索引。
- 已验证：类型检查和 Biome 通过；服务测试 32 项（含 5 项退避、12 项 worker）针对真实 Postgres 通过；变异检查 7 项（去掉围栏、不在领取时加 attempts、最大次数差一、忽略 `next_attempt_at`、去掉行锁、不回收卡住的事件、`PermanentError` 当可重试）都会让相应测试失败，恢复后全部通过。其中去掉围栏和不加 attempts 两项导致的失败数偏多（11、10），原因包含失败后的连锁影响，并不都是各自独立的断言。容器端到端：迁移 `002` 在已有数据的库上应用成功，骨架阶段遗留的 2 个 `pending` 事件被处理为 `done`，合法订单为 `done`，缺 `id` 的 payload 进入 `dead` 且错误信息可读。
- 未验证 / 已知局限：只去掉 `SKIP LOCKED` 而保留 `FOR UPDATE` 时测试不会失败，因为在 READ COMMITTED 下行锁加条件复查仍能保证不重复处理，`SKIP LOCKED` 的价值在吞吐和等待，没有被测试覆盖；多进程部署下的行为和 worker 并发上限没有压测；没有给 worker 设置每个事件的处理超时（处理器挂起会占用到锁超时才被回收，回收后原处理器的结果会被围栏挡掉）；没有指标，死信目前只能查库或等只读 API。
- 重放死信：本轮没有做，需要的是写操作，放在管理端，不放公网（见"看板 API"）。

## CI 与流程取舍

- 迁来的 `repository-safety.yml` 只跑密钥扫描和 Biome，不跑类型检查、测试、构建，所以它的绿色对服务本身说明力很弱。已新增 `.github/workflows/ci.yml`：Postgres 17 服务容器，依次 `pnpm typecheck`、`pnpm test`（repo-tools 和服务两套）、`pnpm build`。收益是：在干净环境复现（`--frozen-lockfile`、全新数据库）、防止忘跑、让将来的必需检查有意义。局限：开发者本机已跑过同样的检查，CI 抓的是环境差异和遗漏，不是新类型的 bug。
- 暂不加 Docker 构建：GitHub 默认运行器是 x86，部署目标是 ARM，构建通过不能证明目标环境没问题；等有自动部署再加（公开仓库可用免费 ARM 运行器，标签和限额未核实）。
- 未迁移 badminton 的 Issue、Plan、Review、Merge 流程（`open-or-update-pr`、`merge-pr` 等）：对单人作品集过重。这是有意取舍，而不是遗漏。计划批准和 PR review 是否触发，由 `AGENTS.md` Project Profile 的 `workflow` 一行声明，这里不再重复。
- 引用 agent-home（2026-11-27，PR #8）：`AGENTS.md` 现在引用 `~/Projects/agent-home/core.md` 并带 Project Profile，选用 `plan`、`execute-plan`、`implementation-review` 三个 skill（最初是 `code-review`，agent-home 改名后更新）。采用的是 `core.md` 的边界、授权（push、合并、部署都要先问；开 PR 不需要单独批准，见 Tooling 迁移）和工作方式；它的 9 步交付流程里，计划批准和 PR review 是否触发由 Project Profile 的 `workflow` 一行声明，合并审批和授权清单不受其影响，上一条"对单人作品集过重"的取舍不变。没有采用 `open-or-update-pr`、`merge-pr`，也没有采用 agent-home 的 guard hook 和 settings 模板（本仓库自己的 `.claude/settings.json` 照旧，见上文 Tooling 迁移）。该路径只在本机存在，VPS、CI 和别人 clone 时指向空，这种情况下以 `AGENTS.md` 自身的规则为准。
- 密钥扫描：自带约 1670 行迁移来的代码；更通用的做法是 CI 里用 gitleaks。待定：保留还是替换。GitHub 自带的 Secret Scanning 和 push protection 已开启。

## 备选（未采用）

- 全 Cloudflare（Workers + D1 + Queues，`*.workers.dev`）：零成本零运维，但技术栈变成 Workers + SQLite，与 Node + Postgres 的外包场景不符，也不适合 DealWatch 这类常驻服务。
- 买域名：每年几欧，地址更稳定，之后可迁移。
- Cloudflare Tunnel：不开入站端口，但需要域名托管在 Cloudflare。

## 推进顺序

先打通端到端的最小骨架，尽早验证还没核实的部署链路（DuckDNS + Caddy 证书 + 防火墙），再往里加功能。

1. 最小骨架（本地）：Fastify 服务，`/healthz` 加 `POST /webhooks/shopify`（验签 + 幂等入库），一条迁移，一组测试；Compose 本地能跑。
2. VPS 基础设施：装 Docker；放行 80/443（OCI Security List + iptables）；注册 DuckDNS；起 `infra`（Caddy + Postgres）；确认证书签发成功、`https://<名字>.duckdns.org/healthz` 可访问。进度（2026-11-27）：OCI 安全列表已放行 TCP 80/443（控制台截图确认）；主机 iptables 在 REJECT 之前插入了 80/443 的 ACCEPT，并用 `netfilter-persistent save` 写入 `/etc/iptables/rules.v4`（读回文件确认，规则文件与装前生效的规则一致）；Docker Engine 29.10.1 和 Compose v5.8.1 已从官方 apt 源安装（arm64），`hello-world` 通过，装后 INPUT 链没变；DuckDNS 子域名 `lab-2026.duckdns.org` 已注册，`dig` 确认解析到 `152.70.17.121`（注意：DuckDNS 创建时会自动填入操作者当前的公网 IP，必须改成 VPS 的地址，否则会公开自己的出口 IP）；`infra` 的配置已写好（`deploy/infra/`，PR #5），并已在 VPS 上启动：证书签发成功，外网访问 80/443 正常（细节见"已核实 / 未核实"）。应用的 compose（`deploy/webhook-hub/`，PR #10）已在 VPS 上运行并验证（见"应用 compose"一条）。未完成、未验证：Caddyfile 改动后单文件挂载的表现、README 里"新增项目数据库"流程（含 `sudo --preserve-env`）。
3. 部署骨架：创建 GitHub 仓库并推送，在 VPS 上部署，用模拟发送器从外网打一次。进度（2026-11-27）：仓库已推送，应用已部署在 VPS 上。签名测试请求是在 VPS 上用 `openssl` 加 `curl` 发的（`--resolve` 指向本机的 Caddy，经过 TLS 和 Caddy，但不是真正从外网发出，密钥因此不必离开 VPS）；读 API 则是从外网访问过。步骤在 `deploy/README.md` 的"Test delivery"。独立的模拟发送器脚本已加（`scripts/simulate.ts`，`pnpm simulate`，见下面步骤 4 之后的一条）。
4. 功能补齐：worker、重试、死信（已完成，见上）；只读 API 已完成（`src/read-api.ts`：`GET /events` 按 id 倒序、游标分页、可按 `status`/`topic` 过滤；`GET /events/:id`；`GET /stats` 各状态计数）；CORS 和限流已完成（见下）；接下来：`/metrics`。API 响应不包含 `payload`，列表和详情只返回投递元数据和处理状态（这是为了公网接口不暴露订单内容，待确认）；也不返回 `last_error` 原文（可能含下游地址等内部信息），只给 `has_error` 布尔值。`/stats` 要全表计数，所以在内存里缓存 5 秒（并发请求共享一次查询，失败不缓存）；所有 5xx 统一返回 `{"error":"internal error"}` 并带 `Cache-Control: no-store`（Fastify 会保留抛错前已设置的头，不覆盖的话失败的 `/stats` 会带着 `public, max-age` 被代理缓存），错误详情只写日志。已知未处理：客户端 `max-age` 不扣除服务端缓存已用的时间，看板最多可能看到约两倍窗口（约 10 秒）前的数据；全局错误处理器也改变了 webhook 路由 4xx 响应体的形状（只剩 `error` 字段）。已知未做：按 `status`/`topic` 筛选没有专用索引。读接口改用只读角色见下一条。

- CORS 与限流（`@fastify/cors`、`@fastify/rate-limit`，在 `src/app.ts`）：`CORS_ALLOWED_ORIGINS`（逗号分隔，必须是不带路径的 origin，写错会在启动时报错且只报变量名）只允许 portfolio 的域名，只放行 `GET/HEAD/OPTIONS`；没配置时完全不发 CORS 头。限流只作用于读 API，按客户端 IP，默认每 60 秒 60 次（`RATE_LIMIT_MAX`、`RATE_LIMIT_WINDOW_SECONDS`），超限返回 429 加 `Retry-After`；`/healthz` 不限。**webhook 路由没有限流**（偏离了上面"公网入口防护"里的设想）：平台的投递来自共享地址，限流可能误伤合法投递，它靠验签和 1 MiB 的 body 上限保护；未签名的请求仍要付出一次 HMAC 计算的代价，如果以后需要，放在 Caddy 一层限。`TRUST_PROXY` 默认 `false`；部署在 Caddy 之后设为跳数 `1`（也可填代理地址或 CIDR 列表），这样取的是最近一个受信代理看到的客户端地址，客户端自己写在 `X-Forwarded-For` 最左边的值会被忽略（review 发现：布尔 `true` 信任所有跳并取最左边的值，代理若是追加而不是覆盖，客户端可以每次伪造新地址绕过限流，所以不推荐 `true`）。设错的后果：不信任时所有客户端共用 Caddy 的地址、共享一个桶；跳数多填时仍可能取到伪造值；所以 `app` 端口也不能直接暴露。因为部署一定在 Caddy 之后而默认值是 `false`，忘了设置会让所有访问者共用一个桶、看板自己也被 429（review 发现）：限流开启且 `TRUST_PROXY` 为 `false` 时，第一次收到带 `X-Forwarded-For` 的请求会记一条警告（只记一次）。写部署 compose 时要直接设 `TRUST_PROXY=1`。限流计数在进程内存里，重启清零，只适合单实例。已验证：测试覆盖 CORS 允许和拒绝、预检、429 仍带 CORS 头、webhook 和健康检查不受限、不信任代理 / 信任所有跳 / 跳数三种代理模式（含伪造最左边地址）、`TRUST_PROXY` 配置解析与校验、未设置 `TRUST_PROXY` 时的一次性警告；去掉限流、总是信任所有跳、反射任意 origin、去掉 `exposedHeaders`、去掉 `TRUST_PROXY` 校验、警告每次都记 / 条件不对 / 从不记，这些变异都被测试发现。未验证：没有在 Caddy 之后实际测过 `X-Forwarded-For` 的行为。
- 模拟发送器（`scripts/simulate.ts`，分支 `feat/simulator`）：密钥只从环境变量 `SHOPIFY_WEBHOOK_SECRET` 读，不接受命令行参数，也不打印。场景：`valid`、`duplicate`（同一 `X-Shopify-Webhook-Id` 发两次）、`bad-signature`（用错误密钥签，格式合法的摘要）、`invalid-payload`（签名正确但缺订单 id，worker 会把它送进死信）、`unknown-topic`（没有处理器，worker 标记为 done）；每次运行的 webhook id 唯一；每条投递都和预期的状态码及 `accepted`/`duplicate` 比对，有不符则退出码 1。已验证：测试针对真实 Postgres（应答、入库行数、worker 处理后的状态），把错签名改成用正确密钥签时 3 项测试失败；本地真实服务上跑 `--count 2`，12 条都符合预期。**做不到**：制造可重试的下游失败，因为占位处理器没有这种路径，所以重试和退避只在 worker 测试里覆盖，演示数据里不会出现 `failed` 状态。**未做**：看板按 `source` 区分 `synthetic` / `shopify-dev`，目前 `source` 恒为 `shopify`，模拟数据和真实 Shopify 数据在库里无法区分（这点要在看板之前定：靠 `shop` 域名或新增来源）。还没在 VPS 上从外网跑过。PR #14 review 的 4 条 low 已在 `fix/simulator-followups` 处理：`--url` 里的路径前缀保留（为将来按路径前缀共用主机名准备）；订单 id 由运行 id 派生，跨运行不重复；无法解析的 `--url` 返回退出码 2 并有测试；README 写明它在开发环境运行，不在生产镜像里。
- 读接口改用只读角色（分支 `feat/read-only-role`，PR A；计划第 2 版经独立审查后批准）：迁移 `003` 建视图 `events_public`（没有 `payload` 和 `last_error`，只有 `has_error`），读接口三个查询都读它；只读角色 `webhook_hub_read` 需要数据库的 CONNECT（生产上 PUBLIC 的 CONNECT 已撤销，本地和 CI 没撤销，所以测试辅助函数显式授予）和该视图的 SELECT；视图以所有者权限执行，所以它不需要表的任何权限。以后改动或删除视图用到的列时，要删掉并重建视图，`DROP VIEW` 会连同授权一起删除，所以同一条迁移里要重新授权（迁移 003 的注释里写了）。只读连接池由 `READ_DATABASE_URL`（不含密码）和 `READ_DATABASE_PASSWORD` 配置，两者同时给或同时不给。**坑**：`pg` 在用 `connectionString` 时，不含密码的 URL 会把显式的 `password` 覆盖为空，然后退回 `PGPASSWORD`（生产上是所有者的密码），所以只读池解析 URL 后分字段传参，不用连接串（计划审查发现，本地复现，有测试和变异检查）。`READ_DATABASE_URL` 用和连接池同一个严格解析函数校验：带查询参数（如 `sslmode`）、片段、密码、多段路径、非法转义、端口 0 都在启动时拒绝，而不是被悄悄丢掉；IPv6 的方括号会去掉（PR #16 review 发现）。只读池连接超时 5 秒（`pg` 默认永不超时）。没配置时退回读写池并记 warn；配置了就在 `listen` 之后、不等待地探测一次 `SELECT 1 FROM events_public LIMIT 0`，失败记 error 但不退出（用不可达地址实测：`/healthz` 第 1 秒就是 200，读接口 5 秒后 500，探测记超时 error）（webhook 接收比看板重要；`/healthz` 只查主池，所以只读角色坏了时容器仍显示 healthy，只有读接口 500）。已验证：服务测试 93 项（权限：读表和 payload、写视图和表都被拒；`PGPASSWORD` 为错误值时只读池仍以自己的角色登录；探测成功与失败；配置校验）；变异 5 项（只读池用连接串、给整张表授权、视图带 payload、探测不记日志、读接口用主池）都被测试发现；本地真实服务三种情况：未授权 500、授权后 200、密码错误 500 且启动记 error，`/healthz` 都是 200，日志里没有密码。未做（PR B）：应用 compose、README 的建角色步骤（必须含 `GRANT CONNECT`）、VPS 上线；加固也放在 PR B：有 CONNECT 的只读角色默认还能建临时表，也能拿到 `src/migrate.ts` 用的 advisory lock（727001），从而挡住启动时的迁移，所以 "不能写" 并不完全成立，计划 `REVOKE TEMP ON DATABASE webhook_hub FROM PUBLIC` 并给角色设语句超时；`server.ts` 的接线只有手工端到端验证，没有自动测试；infra 的 compose 和 initdb 有意不改（给 Postgres 加环境变量会让容器重建，`:?` 会挡住所有 infra 命令）。
- 只读角色的部署（PR B，分支 `feat/read-only-role-deploy`）：应用 compose 设 `READ_DATABASE_URL` 和 `READ_DATABASE_PASSWORD`（后者用 `:?` 必填，缺了直接报错，而不是悄悄退回读写角色）；infra 的 compose 和 initdb 不改。`deploy/README.md` 新增 "Read-only role" 一节，现有 VPS 和全新安装都用它：密码只在应用 `.env` 里（`openssl rand -hex 24`，已存在就不覆盖）；SQL 以超级用户在 `-d webhook_hub` 里执行，可重复执行（视图不存在就报错且不建角色；角色不存在才建；每次都重设密码、限制和授权），授 CONNECT、`public` 的 USAGE、视图的 SELECT，角色设 `CONNECTION LIMIT 10`、`statement_timeout 5s`、`idle_in_transaction_session_timeout 30s`，并 `REVOKE TEMP ON DATABASE webhook_hub FROM PUBLIC`（所有者靠所有权仍可用临时表）；还在 `webhook_hub` 库里撤销 PUBLIC 对全部加锁类 advisory 函数（会话级和事务级、共享和独占、`try` 和阻塞、两种参数形式）的 EXECUTE，再授给 `webhook_hub`（函数权限按数据库生效，别的库不受影响；advisory lock 也按数据库区分）。**迁移锁（PR #17 review 发现，原先当作接受的风险，而且低估了）**：`src/migrate.ts` 在 `listen` 之前用阻塞的 `pg_advisory_lock(727001)` 等锁、没有超时，所以任何能拿到这把锁的会话都会让服务一直起不来（没有 `/healthz`，Caddy 返回 502，收不了 webhook），不只是“拖慢”；`statement_timeout` 管不到会话级的锁。现在只读角色调用这些函数都被拒。不设 `idle_session_timeout`：服务端关闭读池里的空闲连接时，因为所有连接池都没有 `error` 监听器，整个进程会崩溃（webhook 也停），直到 Docker 重启它；Postgres 重启时今天就会这样，属于另一项改动。上线顺序（PR #17 review 发现原先写的顺序在合并后无法照做：拉到的 compose 已要求密码，`.env` 里还没有时 compose 的所有命令都报错）：现有 VPS 先写密码（A），再按 Updating 拉代码、重建（迁移 003 运行，读接口到 C 之前是 500，webhook 和 `/healthz` 不受影响），然后执行 SQL（B），再用新容器重启应用（C，`--no-build --force-recreate`，这样启动探测针对最终配置、日志从空开始），最后检查（D）；全新安装在 First start 里已经写了密码，之后做 B、C、D。第三轮（PR #17 复查的 low）：D 步先等容器 `healthy` 再多等几秒（启动探测在 `listen` 之后异步执行，最多等 5 秒），只匹配表、视图、函数和临时表的权限错误（原先连不上数据库也会显示 denied），先查 `count(*)` 确认能连接；回滚时临时改过的 `compose.yaml` 要在下次更新前 `git checkout` 还原。实测：授权正常时 4 个 denied，撤销 CONNECT 或角色不存在时 4 个 NOT DENIED 且 `count(*)` 显示连接错误；等待那一行能匹配 `docker compose ps` 的 `(healthy)`。备份写到恢复步骤时要注意：以 `webhook_hub` 身份恢复会丢掉函数权限的撤销（只有 WARNING），要以超级用户恢复或恢复后重跑 B 步。已验证（第二轮，修正后的 README）：用 bash 原样执行 README 的 B 步和 D 步代码块（只把 `sudo docker compose exec` 换成 `docker exec`）：`.env` 里没有密码时提示并停止、不建角色；迁移前报错、不建角色；服务启动跑完迁移后执行 B 两次都成功；重启后读接口 200、没有 warn 或 error、日志里没有密码、所有者仍能拿迁移锁；D 的四项都显示 denied；只读角色调用事务级、共享、两参数的加锁函数都被拒。第一轮验证：在和生产同配置的临时 Postgres 17（`postgres` 超级用户，同一个 initdb，PUBLIC 的 CONNECT 已撤销）上，从 README 原样抽出 SQL 执行：迁移前执行时报错退出且没有建角色；服务首次启动时角色不存在，读接口 500、`/healthz` 200、启动探测记 error；执行 SQL 两次都成功；以只读角色读 `payload`、更新视图、建临时表都被拒，读视图成功；所有者仍能建临时表；重启后读接口 200，没有 warn 或 error，日志里没有密码。未验证：VPS 上的执行（`sudo --preserve-env`、`\getenv`），以及容器内本地 socket 免密登录这一假设在 VPS 的镜像上是否成立。
- 应用部署脚本（分支 `feat/deploy-script`，计划第 2 版经独立审查后批准）：选方案 1，在 VPS 上构建，`deploy/webhook-hub/deploy.sh` 一条命令完成更新（`deploy.sh`）、换新容器（`--recreate`）、回滚（`--rollback <tag>`）。没有照搬 badminton-club-app 的 `production-deploy.mjs`（本机构建、`docker save | ssh docker load`、release 分支、镜像架构和标签核对、release 状态文件）：那套和 IONOS、nginx、Mongo、两个镜像绑定，改写成本高；这里只有一个服务，VPS 上构建约 27 秒，痛点是手工步骤多而不是在哪构建。以后升级到方案 2（本机构建再传镜像）的条件：DealWatch 也部署到这台机器，或在 VPS 上构建开始失败、变慢、挤占内存。脚本要点（计划审查发现的）：以普通用户运行，只给 docker 加 `sudo`，拒绝 root（`sudo` 下的 git 会在 `.git` 里留下 root 的文件）；要求在 `main` 且跟踪 `origin/main`、被跟踪文件没改过（回滚只警告，因为 README 的撤销步骤会临时改 `compose.yaml`）；`flock` 锁文件放在 `.git` 里；拉代码后先 `compose config -q`，缺新的必填变量时在构建前停下、旧容器不动；按改动打印提示（infra、Caddyfile、迁移、compose 和 `.env.example`、脚本自身）；每次都 `--force-recreate`（镜像没变时 compose 不会换容器）并 `--wait --wait-timeout 150`（容器崩溃循环几秒内失败）；再经 Caddy 查 `/healthz`，`/stats` 只报告不判失败；只在旧版本是有效标签且镜像还在时打印回滚命令；“当前运行的版本”按 compose 的项目和服务标签查容器，不依赖配置能解析（模拟里发现：原先用 `compose ps`，配置坏了时会把上一版报成 none）；失败不自动回滚。已验证：本地模拟（Ubuntu 24.04 容器里的普通用户、经 `sudo` 用 docker、git 2.43、独立的测试仓库和 origin、同一个 initdb 的 Postgres、前置 Caddy），用例见 `deploy/README.md` 的 Notes；ShellCheck 0.10 无告警。PR #18 review 后的修正：改动提示改为对比“正在运行的版本”和新版本（第一次在 VPS 上必须先手动拉代码才能拿到脚本，原先这种情况下迁移和 compose 的提示都不会出现）；`deploy/infra` 有改动时在构建前停下，用 `--infra-applied` 确认已更新 infra 后继续；在 `.git/deploy-good-revisions` 里记录通过全部检查的版本（最近 20 个），回滚提示优先用其中最新的、不是当前的那个（失败的部署会留下自己的容器，原先连续失败或从失败恢复后会提示回滚到坏镜像，模拟里实际出现过）；按标签查容器时排除 `compose run` 的一次性容器，查询失败直接报错而不是当成首次部署；compose 一律带 `-p webhook-hub`，直接用 docker 时用 `env -i` 清空环境（shell 里的 `COMPOSE_PROJECT_NAME` 等不再生效）；`git pull` 时关闭锁的文件描述符；代理检查失败时的报错写明原因；git 报 dubious ownership 时原样显示并提醒不要加 `safe.directory`。这些都在新的 Ubuntu 模拟里逐项验证过。复查（4 条 low）后：打印的命令用绝对路径；拒绝多余参数；检查 docker 权限和实际调用用同一套环境（直接调用时保留 `DOCKER_HOST`、`DOCKER_CONTEXT`、`DOCKER_CONFIG`）；运行中的版本不是提交时（如手工打的标签），对比基准取通过检查的版本里最新的、且是提交的那个，普通重跑不能绕过 infra 那一关（模拟里第一版修法仍可绕过，因为回滚也会记成通过检查的版本，已改正）；只有需要注意的改动才打印标题。未验证：VPS 上的免密 `sudo`、真实域名和证书、arm64 构建、Compose 5.8。
- 只读角色和 `deploy.sh` 在 VPS 上线（2026-12-01，已核实）：`ubuntu` 用户的 `sudo docker` 免密，但裸 `sudo -v` 要密码——sudoers 的 `verifypw` 默认为 `all`，要求用户的**所有**条目都是 NOPASSWD，而该用户同时匹配默认的 `%sudo` 规则（要密码；原因是根据 `sudo -n true`、`sudo -n docker ps` 成功而 `sudo -n -v` 失败推断的，`/etc/sudoers.d` 读不了，没直接看到规则）。`deploy.sh` 因此改为先试 `sudo -n true`，失败才回退 `sudo -v`（PR #19）。上线顺序按 README：第一次 `deploy.sh`（构建 `5b34b3f`，约 15 秒，容器 healthy，`/healthz` ok，迁移 003 随启动执行，`/stats` 此时 500 符合预期）→ 第 B 步 SQL 在 VPS 上一次成功（无 ERROR，`sudo --preserve-env` 和 `\getenv` 都可用）→ 第 C 步 `deploy.sh --recreate`（`/stats` 200）→ 第 D 步：启动日志里没有回退警告或读角色报错，`/events`、`/stats` 为 200，`count(*)` 返回 1，四条越权查询（读 `events.payload`、更新视图、建临时表、`pg_try_advisory_lock`）全部 denied。第 A 步的密码在这之前已经写在 `.env` 里。第一次运行时没有已记录的好版本，所以脚本提示“没有其他可回滚的镜像”，属预期。仍未验证：`--rollback`、失败路径、真实的 `deploy.sh` 更新（有新提交时）在 VPS 上的行为、读池密码认证之外的重启后表现（只测了容器重建一次）。
- 连接池 `error` 监听器（分支 `fix/pool-error-listeners`，2026-12-01）：pg 的池在空闲连接断开（Postgres 重启、后端被终止、网络中断）时会发出 `error` 事件，没有监听器时 EventEmitter 会直接抛出，整个进程崩溃（webhook 也停），要等 Docker 重启。新增 `src/pool-errors.ts` 的 `logPoolErrors`，在 `server.ts` 里给主池、worker 池和读池各挂一个，只记 error 日志（带池名），池自己丢弃坏连接、下次查询时重连。使用中的连接出错会走调用方的查询，不经过这里。测试用 `pg_terminate_backend` 杀掉空闲连接：有监听器时记一条日志且池仍可用；另一条测试说明没有监听器时会抛出未捕获异常；去掉 `pool.on('error')` 的变异会被发现。未验证：`server.ts` 里三处挂载没有自动化测试（和之前一样没有覆盖 `server.ts` 的接线）；没有在 VPS 上真的重启 Postgres 验证。仍然不设 `idle_session_timeout`（现在不会崩了，但也没有需要它的理由）。
- 本机一条命令部署（分支 `feat/deploy-prod-script`，2026-12-01）：`pnpm deploy:prod` 运行 `scripts/deploy-prod.sh`，经 ssh 在 VPS 上执行 `deploy.sh`（参数原样转发，用 `printf %q` 转义）。主机来自环境变量 `DEPLOY_HOST`（主机名或 `~/.ssh/config` 别名），仓库里不放任何地址；`DEPLOY_DIR` 默认 `/opt/webhook-hub`。校验：主机不能以 `-` 开头（否则会被 ssh 当成选项）、不含空格或特殊字符，目录必须是绝对路径。部署的是 VPS 上 `git pull` 拿到的 `origin/main`，不是本地工作区。没有选 GitHub Actions 自动部署：要把能进生产机的 SSH 密钥放进 CI。仍然没有换成方案 2（本机构建再传镜像），触发条件不变。已验证：用假 `ssh` 检查参数传递、拒绝非法主机和目录、带 `;` 的参数被转义。2026-12-01 在 VPS 上验证：从 Mac 用 `pnpm deploy:prod`（`DEPLOY_HOST` 是 `~/.ssh/config` 里的别名）部署 `77546b4`，没有终端的 ssh 会话里 `sudo -n true` 路径可用、没有密码提示；这是 `deploy.sh` 第一次在有新提交时的真实更新：拉到新提交、构建、重建容器、`Healthy`、`/healthz` ok、`/stats` 200，打印了运行前版本 `a7106ad`、通过检查的最新版本和指向 `a7106ad` 的回滚命令（并提醒回滚不撤销迁移）。未验证：`--rollback` 本身、失败路径、ssh 断线后的重跑。
- 不做“合成数据 / 真实数据”区分（2026-12-07）：库里现在全是合成数据，所以 `synthetic` 字段对每一行都一样，过滤和拆分统计没有信息量；要在仪表盘上声明“这是模拟数据”，写一句固定说明就够，不需要后端字段。只有合成数据和真实投递同时存在（接上 Shopify 开发商店）时才有区别，那时 `shop` 字段已经能区分：模拟默认 `demo.myshopify.com`，开发商店有自己的域名，仪表盘可以按 `shop` 过滤。所以之前说的“仪表盘接入之前必须定下来”不成立，改为接入开发商店时再评估。备选做法留作参考：A 在读 API 里按 `event_id` 前缀（`sim-`、`vps-test-`）推导 `synthetic`，不改表；B 加显式列，要迁移、重建视图并重新授权，属于 risky。
- 仪表盘对接前提核对（2026-12-07，只读）：(1) `CORS_ALLOWED_ORIGINS` 在 `.env.example` 里是注释掉的，compose 默认空，空就不发任何 CORS 头；对公开接口带一个未列出的 Origin 发 GET，响应里没有 `access-control-*`（这符合“没设”和“设成了别的 origin”两种情况，无法区分），所以浏览器里的看板要从 portfolio 的域名调用，必须先在 VPS 的 `.env` 里设成那个 origin（不带路径），再用 `deploy.sh --recreate` 生效；如果看板在服务端取数（构建时快照或服务端渲染），就不需要 CORS。(2) 限流每个客户端 IP 每分钟 60 次，一个看板每几秒轮询一次够用；若由单个服务端代取，所有访问者共用这一个桶。(3) 字段：`/events` 有 id、source、event_id、correlation_id、topic、shop、status、attempts、received_at、next_attempt_at、processed_at、has_error，可按 status 和 topic 过滤、最多 100 条、游标翻页；`/stats` 只有总数和按状态计数。没有时间范围过滤、没有按 shop 过滤、没有吞吐或延迟统计（延迟可由 processed_at 减 received_at 在前端算）；第一版看板够用，要画时间序列时再补接口。(4) 现在库里只有 1 条事件（`vps-test-001`），看板几乎是空的；要有可展示的数据，需要往 VPS 灌模拟数据，但模拟发送器要读 `SHOPIFY_WEBHOOK_SECRET`，而这个值只在 VPS 的 `.env` 里，VPS 上没有 Node 和 pnpm（只有 Docker）：灌数据的方式还没定。
- 不做数据库备份（2026-12-07）：库里只有模拟发送器生成的合成数据和自己的测试投递，边界规定演示数据只能是合成的或来自 Shopify 开发商店这类沙盒，不接入真实客户数据，所以丢了不用恢复，重新运行 `pnpm simulate` 即可；表结构由迁移重建，代码和配置在 git 里，镜像可以重新构建；密钥在 VPS 的 `.env` 里，不在库中，备份数据库也备份不了它们。真正的风险是整机丢失后的重建（靠 `deploy/README.md` 的 First start，没有整体演练过）和 `.env` 丢失（数据库密码可以重新生成，Shopify 的 webhook 密钥要在开发商店里重新取；建议自己在密码管理器里留一份，不放进仓库）。重新评估的条件：库里出现无法重新生成的数据，比如接入真实店铺的订单事件或需要长期保留的历史。
5. portfolio 加看板和降级快照。
6. 运维：（不做数据库备份，见“不做数据库备份”一条）日志轮转，镜像定期 prune；容器内存限制（Postgres 约 512 MB，Node 约 256 MB，Caddy 约 64 MB）。
7. 可选：接 Shopify 开发商店，在 README 放截图或录屏。

## 对外动作（每次先征求同意）

创建 GitHub 仓库、推送、部署、注册 DuckDNS / Shopify Partner 等账号。Oracle 控制台由用户自己操作，Claude 只给出选项。

## 待办

- ~~1 到 2 天后再看一次 OCI Cost Analysis~~：2026-11-15 已确认 €0。部署后再看一次（不再计划用 Object Storage 做备份）。
- 容量与风险：这台机器约放 5 到 10 个小服务；系统盘小，只有一个公网 IP，单机无冗余。README 里直接写明。
