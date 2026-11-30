#!/usr/bin/env python3
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def read_tfvars(path):
    values = {}
    for line in path.read_text().splitlines():
        m = re.match(r"^\s*(\w+)\s*=\s*(.+?)\s*$", line)
        if not m:
            continue
        raw = m.group(2).strip('"')
        if raw in ("true", "false"):
            values[m.group(1)] = raw == "true"
        elif re.fullmatch(r"\d+", raw):
            values[m.group(1)] = int(raw)
        else:
            values[m.group(1)] = raw
    return values


def estimate(env, prices, nat_gb, lcu, log_gb, ecr_gb, autoscaled):
    v = read_tfvars(ROOT / "infra" / "envs" / f"{env}.tfvars")
    hours = prices["hours_per_month"]
    vcpu = v["task_cpu"] / 1024
    mem_gb = v["task_memory"] / 1024
    rows = []

    def tasks(count):
        return count * (vcpu * prices["fargate_vcpu_hour"] + mem_gb * prices["fargate_gb_hour"]) * hours

    baseline = v["orders_api_desired_count"] + v["notify_svc_desired_count"]
    peak = v["orders_api_max_count"] + v["notify_svc_max_count"]
    count = peak if autoscaled else baseline
    label = "at autoscaling ceiling" if autoscaled else "at baseline"
    rows.append((f"Fargate tasks ({count} x {vcpu} vCPU / {mem_gb} GB, {label})", tasks(count)))
    rows.append(
        (
            f"NAT gateways ({v['nat_gateway_count']}) and {nat_gb} GB",
            v["nat_gateway_count"] * prices["nat_hour"] * hours + nat_gb * prices["nat_gb"],
        )
    )
    rows.append((f"Load balancer and {lcu} LCU", (prices["alb_hour"] + lcu * prices["alb_lcu_hour"]) * hours))
    mode = "multi" if v["db_multi_az"] else "single"
    rows.append(
        (f"RDS {v['db_instance_class']} {mode}-AZ", prices["rds_instance_hour"][v["db_instance_class"]][mode] * hours)
    )
    rows.append(
        (f"RDS storage {v['db_allocated_storage']} GB gp3", v["db_allocated_storage"] * prices["rds_gp3_gb_month"][mode])
    )
    rows.append(("Secrets Manager (3 secrets: RDS admin, app user, Django key)", 3 * prices["secret_month"]))
    alarm_metrics = 17
    rows.append((f"CloudWatch alarms ({alarm_metrics} alarm metrics)", alarm_metrics * prices["alarm_metric_month"]))
    rows.append(
        (
            f"Logs ({log_gb} GB ingested, kept {v['log_retention_days']} days)",
            log_gb * prices["logs_ingest_gb"] + log_gb * prices["logs_storage_gb_month"] * (v["log_retention_days"] / 30),
        )
    )
    rows.append((f"ECR ({ecr_gb} GB)", ecr_gb * prices["ecr_gb_month"]))
    return rows


def main():
    ap = argparse.ArgumentParser(description="Estimate monthly AWS cost from infra/envs/<env>.tfvars without deploying.")
    ap.add_argument("env", choices=["staging", "production"])
    ap.add_argument("--nat-gb", type=float, default=None)
    ap.add_argument("--lcu", type=float, default=None)
    ap.add_argument("--log-gb", type=float, default=None)
    ap.add_argument("--ecr-gb", type=float, default=2.0)
    ap.add_argument("--peak", action="store_true", help="assume every service runs at its autoscaling ceiling")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()

    prices = json.loads((ROOT / "scripts" / "prices.eu-west-1.json").read_text())
    defaults = {"staging": (10, 1, 1), "production": (50, 2, 5)}[a.env]
    nat_gb = a.nat_gb if a.nat_gb is not None else defaults[0]
    lcu = a.lcu if a.lcu is not None else defaults[1]
    log_gb = a.log_gb if a.log_gb is not None else defaults[2]
    rows = estimate(a.env, prices, nat_gb, lcu, log_gb, a.ecr_gb, a.peak)
    total = sum(c for _, c in rows)

    if a.json:
        print(json.dumps({"env": a.env, "total": round(total, 2), "items": {k: round(c, 2) for k, c in rows}}, indent=2))
        return
    print(f"{a.env}: prices from {prices['source']}")
    for name, cost in rows:
        print(f"  {cost:8.2f}  {name}")
    print(f"  {total:8.2f}  TOTAL per month (excludes: public IPv4, KMS keys, dashboards, data transfer out, Route 53)")


if __name__ == "__main__":
    main()
