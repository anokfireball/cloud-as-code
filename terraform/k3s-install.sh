#!/bin/bash

wait_lb() {
while [ true ]
do
  curl --output /dev/null --silent -k https://${k3s_url}:6443
  if [[ "$?" -eq 0 ]]; then
    break
  fi
  sleep 5
  echo "wait for LB"
done
}

applyCcmSecrets() {
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: oci-cloud-controller-manager
  namespace: kube-system
data:
  cloud-provider.yaml: ${oci_cloud_provider_config}
  config.ini: ${oci_config_ini}
EOF

  kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: oci-volume-provisioner
  namespace: kube-system
data:
  config.yaml: ${oci_volume_provisioner_config}
EOF
}

applyCcmManifests() {
  BASE_URL="https://raw.githubusercontent.com/oracle/oci-cloud-controller-manager/refs/tags/${oci_ccm_version}/manifests/cloud-controller-manager"
  kubectl apply -f $BASE_URL/oci-cloud-controller-manager-rbac.yaml
  kubectl apply -f $BASE_URL/oci-cloud-controller-manager.yaml
}

applyCsiManifests() {
  BASE_URL="https://raw.githubusercontent.com/oracle/oci-cloud-controller-manager/refs/tags/${oci_ccm_version}/manifests/container-storage-interface"
  kubectl apply -f $BASE_URL/oci-csi-controller-driver.yaml
  kubectl apply -f $BASE_URL/oci-csi-node-driver.yaml
  kubectl apply -f $BASE_URL/oci-csi-node-rbac.yaml
  kubectl apply -f $BASE_URL/storage-class.yaml
  BASE_URL="https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/refs/tags/${external_snapshotter_version}/client/config/crd"
  kubectl apply -f $BASE_URL/snapshot.storage.k8s.io_volumesnapshotclasses.yaml
  kubectl apply -f $BASE_URL/snapshot.storage.k8s.io_volumesnapshotcontents.yaml
  kubectl apply -f $BASE_URL/snapshot.storage.k8s.io_volumesnapshots.yaml
}

patchOracleControlPlaneWorkloads() {
  local patch='{"spec":{"template":{"spec":{"nodeSelector":null,"affinity":{"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists"}]}]}}}}}}}'

  kubectl patch daemonset oci-cloud-controller-manager -n kube-system --type merge -p "$patch"
  kubectl patch deployment csi-oci-controller -n kube-system --type merge -p "$patch"
}

writeGatusPushScript() {
  install -m 0755 /dev/stdin /usr/local/bin/gatus-push <<'EOF'
#!/bin/bash
set -euo pipefail

source /etc/default/gatus-push

if [[ -z "$${GATUS_PUSH_URL:-}" || -z "$${GATUS_PUSH_BEARER_TOKEN:-}" ]]; then
  echo "GATUS_PUSH_URL or GATUS_PUSH_BEARER_TOKEN is missing" >&2
  exit 1
fi

curl --fail --show-error --silent --max-time 10 --globoff -X POST "$GATUS_PUSH_URL" -H "Authorization: Bearer $GATUS_PUSH_BEARER_TOKEN"
EOF
}

writeGatusPushEnv() {
  local url bearer_token
  url=$(printf '%s' '${gatus_push_targets_base64}' | base64 -d | jq -r --arg instance_display_name "$instance_display_name" '.[$instance_display_name].url // empty')
  bearer_token=$(printf '%s' '${gatus_push_targets_base64}' | base64 -d | jq -r --arg instance_display_name "$instance_display_name" '.[$instance_display_name].bearer_token // empty')

  if [[ -z "$url" || -z "$bearer_token" ]]; then
    echo "No Gatus push URL or bearer token configured for node $instance_display_name" >&2
    exit 1
  fi

  printf 'GATUS_PUSH_URL=%q\nGATUS_PUSH_BEARER_TOKEN=%q\n' "$url" "$bearer_token" | install -m 0600 /dev/stdin /etc/default/gatus-push
}

writeGatusPushUnits() {
  install -m 0644 /dev/stdin /etc/systemd/system/gatus-push.service <<'EOF'
[Unit]
Description=Push node health to Gatus external endpoint
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/gatus-push
EOF

  install -m 0644 /dev/stdin /etc/systemd/system/gatus-push.timer <<EOF
[Unit]
Description=Run Gatus node health push on a schedule

[Timer]
OnCalendar=${gatus_push_schedule}
Persistent=true

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now gatus-push.timer
}

installHostFirewall() {
  printf '%s' '${host_firewall_nft_base64}' | base64 -d | install -m 0644 /dev/stdin /etc/host-firewall.nft || return 1
  printf '%s' '${host_firewall_service_base64}' | base64 -d | install -m 0644 /dev/stdin /etc/systemd/system/host-firewall.service || return 1
  nft -c -f /etc/host-firewall.nft || return 1
  systemctl daemon-reload || return 1
  systemctl enable --now host-firewall.service
}

installServingCertP384() {
  printf '%s' '${k3s_serving_cert_script_base64}' | base64 -d | install -m 0755 /dev/stdin /usr/local/bin/k3s-serving-cert-p384 || return 1
  printf '%s' '${k3s_serving_cert_service_base64}' | base64 -d | install -m 0644 /dev/stdin /etc/systemd/system/k3s-serving-cert-p384.service || return 1
  printf '%s' '${k3s_serving_cert_timer_base64}' | base64 -d | install -m 0644 /dev/stdin /etc/systemd/system/k3s-serving-cert-p384.timer || return 1
  systemctl daemon-reload || return 1
  systemctl enable --now k3s-serving-cert-p384.timer || return 1
  systemctl start k3s-serving-cert-p384.service || true
}

# Oracle's image firewall rejects k3s traffic; host_firewall (host-firewall.nft.tftpl) replaces it below.
/usr/sbin/netfilter-persistent stop
/usr/sbin/netfilter-persistent flush
systemctl stop netfilter-persistent.service
systemctl disable netfilter-persistent.service

apt-get update
apt-get install -y software-properties-common jq unattended-upgrades nftables

if ! installHostFirewall; then
  exit 1
fi

DEBIAN_FRONTEND=noninteractive apt-get upgrade -y

cat > /etc/apt/apt.conf.d/20auto-upgrades <<'APTEOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
APTEOF

cat > /etc/apt/apt.conf.d/50unattended-upgrades <<'APTEOF'
Unattended-Upgrade::Allowed-Origins {
    "$${distro_id}:$${distro_codename}-security";
    "$${distro_id}ESMApps:$${distro_codename}-apps-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
APTEOF

systemctl enable --now unattended-upgrades

# Fix /var/log/journal dir size
echo "SystemMaxUse=100M" >> /etc/systemd/journald.conf
echo "SystemMaxFileSize=100M" >> /etc/systemd/journald.conf
systemctl restart systemd-journald

instance_display_name=$(curl -s -H "Authorization: Bearer Oracle" -L http://169.254.169.254/opc/v2/instance | jq -r '.displayName')

if ! writeGatusPushScript || ! writeGatusPushEnv || ! writeGatusPushUnits; then
  exit 1
fi

k3s_install_params=("--tls-san ${k3s_url}")
k3s_install_params+=("--disable traefik")

instance_ocid=$(curl -H "Authorization: Bearer Oracle" -L http://169.254.169.254/opc/v2/instance/id)
k3s_install_params+=("--disable-cloud-controller")
k3s_install_params+=("--disable servicelb")
# Gateway API CRDs are owned by the envoy-gateway-crds Argo app (experimental channel).
k3s_install_params+=("--disable gateway-api-crd")
k3s_install_params+=("--kubelet-arg cloud-provider=external")
k3s_install_params+=("--kubelet-arg provider-id=oci://$instance_ocid")
# Keep unused image layers from crowding the root filesystem that local-path uses.
k3s_install_params+=("--kubelet-arg image-gc-high-threshold=70")
k3s_install_params+=("--kubelet-arg image-gc-low-threshold=60")
# LB created via CCM uses :10256/healthz for healthcheck, but this is not exposed by default
k3s_install_params+=("--kube-proxy-arg healthz-bind-address=0.0.0.0:10256")

INSTALL_PARAMS="$${k3s_install_params[*]}"

if [[ "${first_instance_display_name}" == "$instance_display_name" ]]; then
  until (curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=${k3s_version} K3S_TOKEN=${k3s_token} sh -s - --cluster-init $INSTALL_PARAMS); do
    echo 'k3s did not install correctly'
    sleep 2
  done

  applyCcmSecrets
  applyCcmManifests
  applyCsiManifests
  patchOracleControlPlaneWorkloads
else
  wait_lb
  until (curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=${k3s_version} K3S_TOKEN=${k3s_token} sh -s - --server https://${k3s_url}:6443 $INSTALL_PARAMS); do
    echo 'k3s did not install correctly'
    sleep 2
  done
fi

until kubectl get pods -A | grep 'Running'; do
  echo 'Waiting for k3s startup'
  sleep 5
done

if ! installServingCertP384; then
  echo 'Failed to install k3s serving certificate helper'
  exit 1
fi
