# device-trust-mesh

Source for the **Agentic Device Trust Mesh** demo: a device simulator, a live UI, an RTCE-style context server (`context-mcp`) and A2A agents that run on Ray Serve (KubeRay) against Confluent Platform and CP Flink.

The GitOps side (topics, Schema CRs, Flink statements, KubeRay, the `RayService` manifest) lives in [osowski/confluent-platform-gitops](https://github.com/osowski/confluent-platform-gitops), under `workloads/device-trust-mesh/`. Its README is the use-case doc: architecture, the A2A-over-Kafka binding, the topic catalogue and runtime configuration. Work is tracked in [Epic #441](https://github.com/osowski/confluent-platform-gitops/issues/441).

## Layout

| Path | Contents |
|---|---|
| `dtm/common/` | `envelope` (mesh envelope), `ids` (deterministic ids), `a2a` (A2A v1.0 record builders and validation), `bus` (`AgentBus`, the agents' only Kafka access: A2A Kafka binding, consume allow-list, replay knobs), `kafka` (client settings), `metrics` and `schemas` (packaged schema loaders) |
| `dtm/simulator/` | Device simulator: device pool bounded by `DEVICE_CAP`, risk scenarios, closed loop on `device.policy-commands` |
| `dtm/mesh/` | Ray Serve application: `runtime` (`AgentRuntime`: poll loop, hot reload, Agent Card lifecycle), `llm` (`LLMProvider`: Ollama, recorded replay, llm-interactions records), `context/` (context table, materializer, MCP tools and REST mirror), `context_mcp` (the `dtm.mesh.context_mcp:app` Serve entry point), `agents/` (the five agents, their shared `kit` and the `AgentHost` Serve wrapper) and one Serve entry point per agent |
| `dtm/ui/` | UI service: an in-memory board fed from Kafka and `context-mcp`, a Server-Sent Events stream and the static page it serves |
| `dtm/prompts/` | Packaged default prompts: `risk.v1`, `enrolment.v1`, `revocation.v1` |
| `dtm/schemas/` | The registered Avro subjects and A2A JSON Schemas, generated from `schemas/` by `scripts/generate_schemas.py` and shipped as package data |
| `tests/` | Unit tests |

Agents read business data (device and customer context, risk signals) **only** through `context-mcp`. They use Kafka directly only for A2A agent-to-agent traffic.

## Agents

Each agent is a Ray Serve deployment that consumes one topic through `AgentBus`, reads business data only from `context-mcp`, and keys every output by `device_id`. Every output carries the mesh envelope: `causationId` is the inbound `messageId`, and `messageId` is derived from the inbound record, so a redelivered record reproduces the same ids.

| Agent | Consumes | Produces | LLM | Serve import path |
|---|---|---|---|---|
| Risk | `agent.tasks.risk` | `agent.task-events`, `agent.tasks.enrolment`, `agent.llm-interactions` | yes | `dtm.mesh.risk:app` |
| Enrolment | `agent.tasks.enrolment` | `agent.task-events`, `device.policy-commands`, `agent.tasks.step-up`, `agent.llm-interactions` | yes | `dtm.mesh.enrolment:app` |
| Step-up | `agent.tasks.step-up` | `agent.task-events`, `device.policy-commands` | no | `dtm.mesh.step_up:app` |
| Compliance | `agent.task-events` | `audit.log`, `agent.task-events` | no | `dtm.mesh.compliance:app` |
| Revocation | `agent.tasks.revocation` | `agent.task-events` | no | `dtm.mesh.revocation:app` |

A task is a `task` (`SUBMITTED`), a `WORKING` status, an artifact and a final status: `COMPLETED`, `REJECTED`, `FAILED` or `AUTH_REQUIRED`. A task that raises ends `FAILED` with `ExceptionType: message` as its status text, and the record is committed.

- **Risk failure:** if the model call fails or its output is invalid, or context is not `OK` with a `contextSeq`, the risk task ends `FAILED` with no hand-off. The `agent.llm-interactions` record is still written.
- **Enrolment failure:** if the model call fails or its output is invalid, the decision becomes `CHALLENGE` with guardrail `LLM_OUTPUT_INVALID`.
- **Challenge decision:** a `CHALLENGE` emits an `enrolment-decision` artifact (`CHALLENGED`) and hands off to step-up before the task ends `AUTH_REQUIRED`. `RESOLVE_CHALLENGE`, carrying the enrolment `taskId`, resumes that task, emits the final `enrolment-decision` and a policy command (`CHALLENGE_PASSED` allows, `CHALLENGE_FAILED` blocks), and ends it `COMPLETED`.
- **Compliance:** it audits every `artifactUpdate` except `audit-record`. Per audited artifact it owns one task, which emits an `audit.log` record and an `audit-record` artifact and ends `COMPLETED`. It skips every event from `agent:compliance`.

### Guardrails

The Enrolment agent decides without the model for a rooted device or a `COMPROMISED_OS` signal (`DENY`, `COMPROMISED_OS`) and for an already trusted one (`GRANT`, `ALREADY_TRUSTED`). A model `GRANT` becomes `CHALLENGE` when:

| Guardrail | Fires when |
|---|---|
| `NO_RISK_ASSESSMENT` | the request carries no risk assessment (`GRANT` or `GRANT_READ_ONLY`) |
| `RISK_THRESHOLD` | the risk score is at least `challengeAtRiskScore` |
| `UNRESOLVED_SIGNALS` | the risk assessment cites any risk signal |

`challengeAtRiskScore` is an integer from 0 to 100 (default 60), set per agent in `agents.yaml`:

```yaml
agents:
  enrolment:
    guardrails:
      challengeAtRiskScore: 70
```

The Step-up agent picks the method without a model: `MFA_PUSH` when the customer has another `TRUSTED` device, else `OTP` when a cited signal is `OUTDATED_OS` or `COMPROMISED_OS` or the device is rooted, else `BIOMETRIC`.

### Prompts

The packaged prompts in `dtm/prompts/` are the defaults. A `promptRef` resolves to the matching key in the mounted `device-trust-mesh-prompts` ConfigMap first and falls back to the packaged prompt; a ref found in neither makes the config invalid. A ConfigMap key overrides the packaged prompt live, with no pod restart.

## Runtime configuration reload

`AgentRuntime` re-reads `agents.yaml` and the prompt files before every message. An agent's `enabled`, `llm` and `promptRef` changes, and the `bus.policyCommands` mode, take effect on the next message; a disabled agent (or one removed from `agents.yaml`) withdraws its Agent Card and pauses its consumer. Changes to `bus.topicPrefix`, `bus.startPosition`, `bus.startValue`, `bus.allowedConsume`, `bus.mode` and `bus.replayRunId` need a pod restart: the runtime refuses such a config, logs an error and keeps its previous settings.

`agents.yaml` accepts only the top-level keys `llm`, `agents`, `bus` and `context`, and in an agent block only `enabled`, `replicas`, `promptRef`, `llm` and `guardrails`; an unknown key (in those or in `bus`) makes the config invalid. Every agent's settings carry the `context` block: `mcpUrl` (required) is the `context-mcp` endpoint the agent calls, and `waitTimeoutMs` (optional, a positive integer) is validated but not read by `context-mcp`, whose server-side wait comes from `DTM_CONTEXT_WAIT_TIMEOUT_MS`.

An agent consumes its own `agent.tasks.<name>` topic and its card advertises that topic. An observer of `agent.task-events`, such as Compliance, passes `topics=["agent.task-events"]` and `request_topic=None` to `AgentRuntime`; its card lists no interfaces.

## Metrics

`dtm/common/metrics.py` defines the mesh's `dtm_*` metrics: hop, processing, LLM and context-tool latency, materialization lag, STALE lookups, errors and tracked devices. Each one records twice:

- In the `prometheus_client` registry, served at each Serve app's `/metrics` route. Through the Serve proxy that route reaches one replica, so read it only for a single replica; the UI's materialization-lag summary reads context-mcp's.
- In `ray.util.metrics`. Ray's metrics agent on each node (`--metrics-export-port`, 8080 on KubeRay) exports every replica's series as `ray_dtm_*` with a `WorkerId` label; scrape that port and aggregate across workers. Ray estimates a histogram's `_sum` from bucket midpoints, so use its buckets, not averages. Outside a Ray worker, and in the simulator and UI images (no Ray), this side records nothing.

## Logging

Each agent logs a per-task trail on its `dtm` loggers. `AgentRuntime` opens a scope for every record it handles (`dtm/mesh/trail.py`), and every trail field goes in the record's `dtm` dict: `agent`, `task_id`, `context_id`, `device_id`, `step` and the step's own fields. They are nested because Ray Serve deletes a top-level `task_id` from its replica logs.

| `step` | Level | Logged when | Fields |
|---|---|---|---|
| `received` | INFO | The handler has parsed the record and established its task | `topic`, `partition`, `offset` |
| `context` | INFO | Each context tool call returns | `tool`, `status`, `seq` (the context sequence, when there is one), `latency_ms` |
| `model` | INFO | A model call is recorded on `agent.llm-interactions` | `request_hash`, `model`, `latency_ms`, `status`, `guardrail_result`, `llm_interaction_id` |
| `decision` | INFO | The agent emits its result | `artifact`, `outcome`, `rule` on rule paths, plus agent-specific fields |
| `committed` | INFO | The record's offset is committed | `topic`, `partition`, `offset` |
| `skipped` | DEBUG | A record that established no task (invalid, or an event compliance doesn't audit) is committed | `topic`, `partition`, `offset`, `reason` |

An agent logs only the steps it takes: compliance and revocation fetch no context and call no model. A failure inside a task logs at ERROR with `step` set to `handler_failed`, `commit_failed` or `task_failed`, and every other `dtm` record logged during a task carries its ids.

In a Serve replica, `configure_agent_logging` (`dtm/mesh/agents/host.py`) hands the `dtm` records to the `ray.serve` logger, so they land in the replica's log under `/tmp/ray/session_latest/logs/serve/`. Set the RayService application's `logging_config.encoding` to `JSON` for one JSON object per line.

| Variable | Default | Meaning |
|---|---|---|
| `DTM_LOG_LEVEL` | `INFO` | Level of the agents' `dtm` loggers, any case. `WARNING` hides the trail; an unknown name fails the replica's start-up |

## Simulator

`python -m dtm.simulator` runs the device simulator. It produces `ENROL_REQUESTED` and `UNENROL_REQUESTED` events to `device.events`, keyed by `device_id`, and closes the loop: it consumes `device.policy-commands` and answers every `CHALLENGE` command (once, echoing the enrolment's `correlation_id` and `enrolment_task_id`) with `CHALLENGE_PASSED` or `CHALLENGE_FAILED` after 2 s. A `CHALLENGE` command without an `enrolment_task_id` is not answered, because the router drops such an answer. Presenter commands arrive on `simulator.control`.

| Variable | Default | Meaning |
|---|---|---|
| `DEVICE_CAP` | required | Size of the fixed device pool (1 to 500): `dev-0001`..., three devices per customer |
| `SIM_RATE_PER_SEC` | `0.2` | Paced enrolments per second (about one every 5 s), a finite number from 0 to 100 |
| `SIM_SEED` | random | Seed for the scenario mix, device choice and challenge outcomes |
| `DTM_VERSION` | `dev` | Written to each event's `agent_version` |
| `KAFKA_BOOTSTRAP_SERVERS`, `SCHEMA_REGISTRY_URL` | in-cluster addresses | Kafka and Schema Registry endpoints |

Each paced token goes to the injected scenarios first, then to a draw from the mix: 70% `CLEAN` and 7.5% each of `COMPROMISED_OS`, `OUTDATED_OS`, `NEW_DEVICE_ESTABLISHED_ACCOUNT` and `IMPOSSIBLE_TRAVEL`. A device is chosen among those that are new, unenrolled or blocked (or pending for longer than 120 s); when none is left, the simulator unenrols a random trusted device.

| Scenario | What it emits |
|---|---|
| `CLEAN` | Enrolment from a clean device in its home country |
| `COMPROMISED_OS` | Enrolment from a rooted device |
| `OUTDATED_OS` | Enrolment from a device with an OS below the Flink threshold |
| `NEW_DEVICE_ESTABLISHED_ACCOUNT` | Enrolment of a new device on an account older than 90 days that already has a trusted device |
| `IMPOSSIBLE_TRAVEL` | Enrolment from `AU` (`GB` for an `AU` home) for a customer with an event in the last 10 minutes |
| `CHALLENGE` | Enrolment with an outdated OS, to drive the step-up challenge |
| `UNENROL` | Unenrolment of a trusted device |

A scenario with no feasible device falls back to `CLEAN`.

`dtm-ctl` sends the control commands (`python -m dtm.simulator.ctl ...`; it needs the same Kafka and Schema Registry variables). Records are keyed by the scenario name, or `control` when there is none.

```bash
python -m dtm.simulator.ctl start
python -m dtm.simulator.ctl stop
python -m dtm.simulator.ctl rate 1.5                  # 0 to 100; 0 pauses emission
python -m dtm.simulator.ctl inject IMPOSSIBLE_TRAVEL  # queue one ahead of the mix
python -m dtm.simulator.ctl inject OUTDATED_OS --count 3
```

## UI

`python -m dtm.ui` serves a single live page on `DTM_UI_PORT`. It reads five topics (`agent.tasks_human_readable`, `agent.decisions_human_readable`, `agent.task-status_human_readable`, `agent.pair_counts`, `agent.decision_latency`) and polls `context-mcp` for the device table, keeps the result in memory, and pushes changes to the browser over Server-Sent Events (`/events`). The page has four panes, each of which can be maximized (Esc restores): Devices · live above Busiest agent pairs on the left, Agent traffic above Agent activity on the right.

- **Devices · live:** a summary row and a table of devices with customer, trust status, decision reason, time of the last change, event-to-decision latency and freshness (how long the context table took to reflect the change, measured at a 500 ms poll interval). The summary row also shows context materialization p50 / p95, an approximation interpolated from the `dtm_materialization_lag_ms` histogram's growth over the last 60 s (`> 60 s` when it exceeds the largest bucket); it keeps the last values while nothing new is materialized.
- **Busiest agent pairs:** the message rate for each source and target pair as messages per 60 s, normalised from each `agent.pair_counts` row's own window length (the page labels the averaging window, for example `avg over last 5 min`), with a bar and a sparkline of recent windows.
- **Agent traffic:** a graph of the agents with a moving dot per message, and a feed of source, target, kind, device and `topic @ partition:offset`. Clicking an edge filters the feed to that pair; the feed shows while the pane is maximized. A device filter narrows the feed to one device: click its row in Devices · live (click again to clear), or type part of a device id in the box above the maximized feed (case ignored). Edge and device filters combine, and each chip's ✕ clears its own filter.
- **Agent activity:** one card per agent with a speech bubble for its latest message: who it went to, the customer, the device and the action, tinted by outcome. Each bubble stays up for at least 4 s before a newer one replaces it, and hovering a bubble highlights that device's row in the devices table.

Clicking a bubble or a feed row opens the message viewer, which shows the message's human-readable row (the key fields, then the full JSON with a copy button). It reads `GET /messages/{message_id}`; the service holds the most recent 500 messages and answers 404 for anything older.

The **What am I looking at?** button in the header opens an explainer for presenting the demo: the executive summary, a diagram of the agents and the topics they hand off on, and the complete architecture, collapsed by default.

The service reads with `read_committed`, uses a unique `dtm.ui.<uuid>` group id per process, assigns partitions itself and never commits offsets, so a restart does not replay history except for a short warm-up on `agent.pair_counts` and `agent.decision_latency`. `/healthz` returns `kafka_stale_since_ms` and `context_stale_since_ms` (`null` while the source is fresh) and does not fail when an upstream is down.

| Variable | Default | Meaning |
|---|---|---|
| `DTM_UI_CONTEXT_URL` | `http://device-trust-mesh-serve-svc.device-trust-mesh.svc.cluster.local:8000/context-mcp` | `context-mcp` base URL for the device table and the materialization lag histogram |
| `DTM_UI_PORT` | `8080` | Port the page and `/events` listen on |
| `KAFKA_BOOTSTRAP_SERVERS` | `kafka.kafka.svc.cluster.local:9071` | Kafka endpoint |
| `SCHEMA_REGISTRY_URL` | `http://schemaregistry.kafka.svc.cluster.local:8081` | Schema Registry endpoint |

The Kafka listeners are only reachable inside the cluster, so for local work run `python -m dtm.ui --fake`. It feeds the board synthetic data and needs no Kafka or `context-mcp`; open `http://localhost:8080/`.

In a larger deployment, a Confluent REST Proxy, deployed through CFK's KafkaRestProxy resource and using the v2 consumer API, would probably be more dependable over the long run than a custom UI service. The flink-demo cluster only has the brokers' embedded v3 REST API (:8090), which cannot consume. A REST Proxy used from the browser would also have to poll for new records, which works against the freshness story. The custom service is the right choice for the prototype, and its narrow browser-facing contract leaves room to put REST Proxy behind it later.

## Authentication

Every Kafka and Schema Registry client in the mesh (the simulator, `dtm-ctl`, the UI, the agent runtime and the context materializer) takes its connection settings from `dtm/common/kafka.py`. With none of the variables below set, clients connect anonymously. With all five required ones set, Kafka clients authenticate with SASL/OAUTHBEARER, fetching a token from the OIDC token endpoint with the client credentials grant.

| Variable | Required | Meaning |
|---|---|---|
| `KAFKA_SECURITY_PROTOCOL` | yes | librdkafka `security.protocol`; must be `SASL_PLAINTEXT` or `SASL_SSL`, for example `SASL_PLAINTEXT` |
| `KAFKA_SASL_MECHANISM` | yes | Must be `OAUTHBEARER` |
| `KAFKA_OAUTH_TOKEN_ENDPOINT_URL` | yes | OIDC token endpoint |
| `KAFKA_OAUTH_CLIENT_ID` | yes | Client id |
| `KAFKA_OAUTH_CLIENT_SECRET` | yes | Client secret; supply it from a Kubernetes Secret, never in a manifest or image |
| `KAFKA_OAUTH_SCOPE` | no | OAuth scope; omitted from the request when unset |

Setting only some of the five required variables, a mechanism other than `OAUTHBEARER`, or a protocol other than `SASL_PLAINTEXT` or `SASL_SSL` raises a `ValueError` naming the problem when the first client is constructed. Empty values count as unset.

Schema Registry follows Kafka. When Kafka OAuth is configured, every Schema Registry client uses bearer auth with the same client id, client secret, scope and token endpoint, so one set of variables covers both. The Confluent Cloud routing field `bearer.auth.logical.cluster` is sent as the placeholder `confluent-platform`, which Confluent Platform Schema Registry ignores.

## Images

| Image | Dockerfile | Base | Runs |
|---|---|---|---|
| `quay.io/osowski/device-trust-mesh-simulator` | `Dockerfile.simulator` | `python:3.12.16-slim` | `python -m dtm.simulator` (non-root) |
| `quay.io/osowski/device-trust-mesh-ray` | `Dockerfile.ray` | `rayproject/ray:2.59.0-py312-cpu` | The RayService head and workers; Serve imports `dtm.mesh.*:app` |
| `quay.io/osowski/device-trust-mesh-ui` | `Dockerfile.ui` | `python:3.12.16-slim` | `python -m dtm.ui` on port 8080 (non-root) |
| `quay.io/osowski/device-trust-mesh-context` | `Dockerfile.context` | `python:3.12.16-slim` | `python -m dtm.mesh.context` on port 8080 (non-root) |

The [`device-trust-mesh-build-images.yml`](../.github/workflows/device-trust-mesh-build-images.yml) workflow builds all four for `linux/amd64` and `linux/arm64`. Pull requests build without pushing; pushes to `main`, `device-trust-mesh-v*` tags and manual runs push to Quay. All four images share one version: tags look like `v1.0.0-202611021200` (`<repo-version>-<UTC build timestamp>`), plus a floating `:latest`. `<repo-version>` comes from the most recent `device-trust-mesh-v*` tag (`v0.0.0` until one exists). Cut a release by pushing a tag, then take the exact `<version_tag>` from the run it triggered:

```bash
git tag device-trust-mesh-v1.0.0
git push-external origin device-trust-mesh-v1.0.0
```

The dependency pins live in `pyproject.toml` and the base images in the four Dockerfiles. The simulator, UI and context images install the package without the `serve` extra, so they carry no Ray. When the Ray base image changes, change the `ray[serve]` pin and the RayService `rayVersion` with it.

`./build.sh [tag]` builds all four images locally for the host platform (default tag `dev`).

## Development

```bash
cd device-trust-mesh
uv venv -p 3.12 .venv && uv pip install -p .venv -e '.[serve]'
.venv/bin/python -m unittest discover -s tests
```

`context-mcp` serves four MCP tools over streamable HTTP at `/context-mcp/mcp`:

- `get_device_context(device_id, min_seq=None)`: with `min_seq` it waits up to `DTM_CONTEXT_WAIT_TIMEOUT_MS` (default 2000) for that context sequence, then answers `OK`, `STALE` or `NOT_FOUND`. The result's `as_of` carries `materializedAt`, `sourceOffsets` and, only when the device has a context sequence, `contextSeq` (never null). Agents copy `as_of` into an artifact's `asOf` only from an `OK` result that has `contextSeq`.
- `get_customer_context(customer_id)`
- `list_risk_signals(device_id, limit=10)`
- `list_devices(customer_id=None, trust_status=None)`

The same data is mirrored over REST, next to the MCP endpoint: `GET /v1/devices/{device_id}?min_seq=`, `GET /v1/devices?customer_id=&trust_status=`, `GET /v1/customers/{customer_id}`, `GET /v1/devices/{device_id}/signals?limit=`, `GET /healthz` (503 until the materializer has caught up) and `GET /metrics`. Agents call the tools through `dtm.common.context_client.ContextClient`, which retries a `STALE` lookup. The MCP endpoint accepts loopback and `device-trust-mesh-serve-svc` Host headers; `DTM_CONTEXT_ALLOWED_HOSTS` adds more (comma-separated host names).

The same server also runs as a plain process, without Ray, in the `device-trust-mesh-context` image: `python -m dtm.mesh.context` serves the MCP endpoint at `/mcp` and the REST mirror, `/healthz` (readiness: 503 until the materializer has caught up), `/livez` (liveness: 500 once the materializer thread has stopped) and `/metrics` on one port. It needs Kafka and Schema Registry, so run it against a reachable cluster:

```bash
DEVICE_CAP=100 KAFKA_BOOTSTRAP_SERVERS=localhost:9092 SCHEMA_REGISTRY_URL=http://localhost:8081 \
  .venv/bin/python -m dtm.mesh.context
curl localhost:8080/healthz
```

| Variable | Default | Meaning |
|---|---|---|
| `DEVICE_CAP` | required | Size of the device pool; set it to the simulator's value |
| `KAFKA_BOOTSTRAP_SERVERS`, `SCHEMA_REGISTRY_URL` | in-cluster addresses | Kafka and Schema Registry endpoints; the OAuth variables under [Authentication](#authentication) apply |
| `DTM_CONTEXT_PORT` | `8080` | Port to listen on |
| `DTM_CONTEXT_WAIT_TIMEOUT_MS` | `2000` | How long a `min_seq` lookup waits for materialization |
| `DTM_CONTEXT_ALLOWED_HOSTS` | none | Extra `Host` header names the MCP endpoint accepts, comma-separated |

## Schemas

This project is the source of truth for the mesh's Schema Registry schemas. Edit the sources, never the generated files:

- `schemas/src/avro/` holds the Avro records. The shared `Envelope` record is inlined into each value schema.
- `schemas/src/a2a/` holds the mesh payloads. Each A2A topic's JSON Schema (draft 2020-12) narrows the A2A v1.0.1 bundle in `schemas/upstream/` to the mesh's Kafka binding. The generator rejects that bundle if its SHA-256 changes.

`scripts/generate_schemas.py` (Python standard library only) writes the registered schemas to `dtm/schemas/{avro,a2a}/`. It also writes `dtm/schemas/kustomization.yaml`, which publishes each schema as a ConfigMap named `dtm-schema-<subject>` (`.` and `_` become `-`) in the `device-trust-mesh` namespace. The GitOps repo references that directory as a Kustomize remote base, pinned to a release commit, and owns the Schema CRs that point at the ConfigMaps. A new subject therefore also needs a Schema CR there.

```bash
python3 -I scripts/generate_schemas.py           # regenerate dtm/schemas/
python3 -I scripts/generate_schemas.py --check   # exit 1 and list drifted files
```

## Model benchmark

`scripts/benchmark_models.py` times the risk and enrolment prompts on native Ollama (spec §8.6). Each model answers the agents' packaged prompts, schemas and base options (`temperature 0`, `seed 42`, `think false`, `num_ctx 4096`), using the facts the agents build from `context-mcp`. There is one device per scenario: `CLEAN` plus the four injected risk scenarios. The enrolment model never sees `COMPROMISED_OS`, because a guardrail decides it first. The script prints nearest-rank p50/p95 latency, the schema-valid rate, and, per scenario, each model's risk scores and its enrolment decisions before the guardrails apply. The first call per model loads the model and isn't timed.

```bash
ollama pull qwen3:4b && ollama pull qwen3:8b
.venv/bin/python scripts/benchmark_models.py --runs 10 --json bench.json   # --models, --endpoint
```
