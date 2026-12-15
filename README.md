# gbot-monitoring

Monitoring stack for [gBot](https://github.com/vystepanenko/gBot), a Telegram bot written in Go. Everything is
deployed by Flux to a local kind cluster, and one **trace id connects the metric, the trace and the log** of every
Telegram update.

![gBot dashboard](docs/images/dashboard.png)

- [Architecture](#architecture)
- [Quick start](#quick-start)
- [Demo: from an error to its log](#demo-from-an-error-to-its-log)
- [Demo: logs of all nodes](#demo-logs-of-all-nodes)
- [How the trace id gets everywhere](#how-the-trace-id-gets-everywhere)
- [Requirements and where they are met](#requirements-and-where-they-are-met)
- [Repository structure](#repository-structure)
- [Troubleshooting](#troubleshooting)
- [Limitations](#limitations)

## Architecture

```mermaid
flowchart TB
    subgraph github[GitHub]
        stackRepo[gbot-monitoring repo]
        botRepo[gBot repo: Helm chart]
    end

    stackRepo -->|polls| flux
    botRepo -->|polls| flux

    subgraph cluster[kind cluster: 1 control plane + 2 workers]
        flux[Flux]
        operator[OpenTelemetry Operator]
        bot[gBot<br/>OpenTelemetry SDK]
        nodes[All nodes<br/>container logs, kubelet, containerd]
        fluentbit[Fluent Bit<br/>DaemonSet]
        collector[OpenTelemetry Collector]
        tempo[(Tempo)]
        prometheus[(Prometheus)]
        loki[(Loki)]
        grafana[Grafana]

        flux -->|deploys| operator
        flux -->|deploys| bot
        operator -->|creates| collector
        bot -->|traces and metrics, OTLP| collector
        bot -->|JSON logs with trace_id, stdout| nodes
        nodes -->|log files and journal| fluentbit
        fluentbit -->|logs, OTLP| collector
        collector -->|traces| tempo
        collector -->|metrics with exemplars| prometheus
        collector -->|logs| loki
        tempo --> grafana
        prometheus --> grafana
        loki --> grafana
    end
```

Flux applies three layers, each one starts when the previous is healthy: `controllers` (the operator) →
`monitoring` (storages, collector, Fluent Bit, Grafana) → `gbot`. Prometheus also scrapes the cluster and the stack itself.

## Quick start

You need:

- Docker with about 4 GB of free memory, on an x86-64 machine (the bot image is built for `linux/amd64`);
- [kind](https://kind.sigs.k8s.io/) v0.33 or newer, [kubectl](https://kubernetes.io/docs/tasks/tools/) and `make`;
- a bot token from [@BotFather](https://t.me/BotFather). The bot must not run anywhere else with the same token.

```bash
git clone https://github.com/vystepanenko/gbot-monitoring.git
cd gbot-monitoring
make up
```

`make up` creates the cluster, asks for the bot token, installs Flux and waits until everything is ready. The first run
takes several minutes because of the image downloads. The token is stored only in a Kubernetes Secret inside the
cluster. Your default kubeconfig is not changed: the cluster has its own, `~/.kube/gbot-monitoring`.

Then run `make grafana` and open http://localhost:3000. The command keeps running while you use Grafana, stop it with
`Ctrl+C`.

### Commands

| Command | What it does |
|---|---|
| `make up` | Creates the cluster and deploys the stack. Safe to run again |
| `make token` | Replaces the bot token |
| `make status` | Shows the nodes, the Flux resources and the pods |
| `make grafana [options]` | Makes Grafana available on a local port |
| `make down` | Deletes the cluster and its kubeconfig |

Options of `make grafana`:

| Option | Default | Description |
|---|---|---|
| `GRAFANA_PORT=<port>` | `3000` | Local port for Grafana, for example `make grafana GRAFANA_PORT=3030` |

Flux reads the manifests from this GitHub repository, not from the local folder. To try your own changes, fork the
repository, set its URL in `clusters/dev/flux-system/gotk-sync.yaml`, commit and push, then run `make up`. The gBot
version is pinned to a commit in `apps/gbot/gbot.yaml`.

## Demo: from an error to its log

The bot has two commands for the demo: `/demo_error` fails on purpose, `/demo_slow` answers in 1.5–3 seconds. Both replies
contain the trace id.

1. Send `/demo_error` to the bot and wait about a minute. The error appears on **Failed updates per minute**.

2. Hover over the small dot on that graph. The dot is an exemplar: a link from the metric to one particular trace.

   ![Exemplar on the error graph](docs/images/exemplar.png)

3. Click **Query with Tempo**. The trace shows which step failed and why.

   ![Trace of the failed update](docs/images/trace.png)

4. Click the `update demo_error` span, then **Related logs**. Grafana opens the log line of the same update.

   ![Log line of the same trace](docs/images/logs.png)

There are two more ways to the same data:

- **log → trace**: open a line in **gBot logs** and click **View trace**;
- **by the trace id**: copy it from the bot's reply into the **Trace id** field at the top of the dashboard.

  ![Dashboard filtered by a trace id](docs/images/filter.png)

## Demo: logs of all nodes

Fluent Bit runs on every node, the control plane included. It collects the logs of all containers and the systemd
journal of `kubelet` and `containerd`. The lower part of the dashboard shows them by node, next to the resource usage
and the health of the stack itself.

![Node logs and stack health](docs/images/nodes.png)

## How the trace id gets everywhere

1. gBot starts a trace for every Telegram update, with child spans for the Telegram API calls.
2. **Metrics**: the OpenTelemetry SDK attaches the trace id of the current update to the counter and the histogram as an
   exemplar. The collector passes it on in the OpenMetrics format, Prometheus stores it (`exemplar-storage`).
3. **Logs**: gBot writes one JSON line per update with `trace_id` and `span_id`. Fluent Bit parses the line and puts
   both ids into the OTLP log record, Loki keeps them as structured metadata.
4. **Traces** go to Tempo through the same collector.
5. The Grafana data sources link the three by that id: exemplar → Tempo, Loki → Tempo, Tempo → Loki.

The metrics, spans and log fields are described in the
[gBot README](https://github.com/vystepanenko/gBot/tree/bb49ffe1a407428dbff733bbfc23001607d3ec83#observability). Message texts, user names and chat ids
are never recorded.

## Requirements and where they are met

| Requirement | Where |
|---|---|
| Deployed with Flux | `clusters/dev` |
| OpenTelemetry deployed by the operator | `infrastructure/controllers/opentelemetry-operator.yaml`, `infrastructure/monitoring/otel-collector.yaml` |
| Prometheus | `infrastructure/monitoring/prometheus.yaml` |
| Fluent Bit: logs of the project and of all cluster nodes | `infrastructure/monitoring/fluent-bit.yaml` |
| Grafana Loki | `infrastructure/monitoring/loki.yaml` |
| Grafana with the dashboard as code | `infrastructure/monitoring/grafana.yaml`, `infrastructure/monitoring/dashboards/gbot.json` |
| Project instrumented for metrics export | gBot: [`internal/telemetry`](https://github.com/vystepanenko/gBot/tree/bb49ffe1a407428dbff733bbfc23001607d3ec83/internal/telemetry), [`internal/bot/instrument.go`](https://github.com/vystepanenko/gBot/blob/bb49ffe1a407428dbff733bbfc23001607d3ec83/internal/bot/instrument.go) |
| Project instrumented with an end-to-end trace id | The same code, plus Tempo in `infrastructure/monitoring/tempo.yaml` and the links in `grafana.yaml` |

## Repository structure

```
├── Makefile                  # up, status, grafana, down
├── kind.yaml                 # 1 control plane + 2 workers
├── clusters/dev              # what Flux syncs, and in which order
│   └── flux-system           # Flux itself and its source, this repository
├── infrastructure
│   ├── controllers           # OpenTelemetry Operator
│   └── monitoring            # collector, Prometheus, Loki, Tempo, Fluent Bit, Grafana
│       └── dashboards        # dashboard JSON
└── apps/gbot                 # gBot from the Helm chart in its own repository
```

## Troubleshooting

| Problem | What to do |
|---|---|
| `make up` stops while waiting for `monitoring` | Images are still downloading. Run `make up` again, it continues from the same place |
| `make up` stops while waiting for `gbot` | The last log line of the bot shows the reason. For a wrong token run `make token` |
| `address already in use` in `make grafana` | Choose another port with the [`GRAFANA_PORT` option](#commands) |
| The bot doesn't answer | Another instance polls Telegram with the same token, stop it |
| The dashboard has no bot data | Send a command and wait about a minute: metrics are exported every 10 seconds and scraped every 15 |
| Pods fail with `too many open files` | Raise the host limits: `sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288` |

## Limitations

This is a local demo environment:

- metrics, logs and traces are kept inside the pods and are lost when the pods are recreated;
- Grafana is open without a login to anyone who can reach the port, and the port is available only on your machine;
- traffic inside the cluster is not encrypted;
- every storage runs as a single instance;
- p95 is estimated from histogram buckets, so it is approximate and can be higher than the slowest update.
