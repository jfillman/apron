# tests/cases/87-grafana-image.sh (see tests/run.sh)
# group: render
# secs: 2
# needs: lab
echo "== Grafana: the image is set by us, newer than the chart's own and pinned by digest (CVE-2026-142621)"
GF=40-observability/kube-prometheus-stack/application.yaml
has "${LAB}/dev/${GF}" '^            tag: "13\.1\.13"$' "grafana image (dev): 13.1.13"
has "${LAB}/dev/${GF}" '^            sha: [0-9a-f]{64}$' "grafana image (dev): pinned by digest, without the sha256: prefix the chart adds"
