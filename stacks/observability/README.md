# Observability Stack

A full-stack observability solution for your homelab — metrics, logs, traces, alerting, and uptime monitoring all in one compose file.

## Included Services

| Service | Port | URL |
|---|---|---|
| Prometheus | 9090 | https://prometheus.${DOMAIN} |
| Grafana | 3000 | https://grafana.${DOMAIN} |
| Loki | 3100 | https://loki.${DOMAIN} |
| Tempo | 3200 | (internal only) |
| Alertmanager | 9093 | https://alertmanager.${DOMAIN} |
| cAdvisor | 8080 | (internal only) |
| Node Exporter | 9100 | (internal only) |
| Uptime Kuma | 3001 | https://uptime.${DOMAIN} |

## Quick Start

```bash
# 1. Copy and edit environment
cp .env.example .env
nano .env

# 2. Start the stack
docker compose up -d

# 3. Verify all services are healthy
docker compose ps
```

## Setup

### 1. Configure Domain

Set `DOMAIN` in your `.env` file to your public domain (e.g. `homelab.example.com`). All services are exposed via Traefik using subdomains.

### 2. Grafana

Navigate to https://grafana.${DOMAIN} and log in with the credentials from your `.env` file. Grafana is pre-provisioned with:

- **Prometheus** datasource (uid: `prometheus`, url: `http://prometheus:9090`)
- **Loki** datasource (uid: `loki`, url: `http://loki:3100`)
- Auto-provisioned dashboards from `config/grafana/provisioning/dashboards/`

### 3. Prometheus Rules

Alert rules are loaded from `config/prometheus/rules/`:
- `homelab.yml` — ContainerDown, HighCPU, HighMemory, DiskSpaceLow
- `tempo.yml` — Tempo health and ingester alerts

### 4. Alertmanager

Routes alerts to the configured receivers. Edit `config/alertmanager/alertmanager.yml` to set up your notification channels (email, Slack, PagerDuty, etc.).

### 5. Uptime Kuma

Navigate to https://uptime.${DOMAIN} on first run to configure your monitors. Recommended monitors to add:
- Prometheus scrape target health
- Grafana availability
- Traefik / API health endpoints

## Data Retention

| Volume | Default Retention |
|--------|-------------------|
| Prometheus | 15 days |
| Loki | 30 days (configurable in loki-config.yml) |
| Tempo | 72 hours (configurable) |

## Network

All services communicate over an isolated `observability` bridge network. Traefik proxies external traffic based on the `traefik.*` labels defined in the compose file.

## Updating

```bash
docker compose pull
docker compose up -d
```

## Cleaning Up

```bash
# Stop and remove containers, networks, and volumes
docker compose down -v
```

## Troubleshooting

**Prometheus not scraping targets?**
Check the scrape targets at http://localhost:9090/targets.

**Grafana dashboards not loading?**
Ensure the provisioning dashboards directory exists at `../config/grafana/provisioning/dashboards/`.

**Loki not receiving logs?**
Promtail needs access to the Docker socket. Verify `docker.sock` is correctly mounted.
