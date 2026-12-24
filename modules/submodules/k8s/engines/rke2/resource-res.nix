{ config, lib, ... }:
let
  isRke2 = config.libraryofalexandria.cluster.k8sEngine == "rke2";
  isMaster = config.libraryofalexandria.node.type == "master";
  isSingleNode =
    config.libraryofalexandria.cluster.masters.count == 1
    && config.libraryofalexandria.cluster.workers.count == 0;
in
{
  environment.etc."rancher/rke2/config.yaml.d/99-protect-node.yaml".text =
    lib.mkIf isRke2
      (
        if isMaster then
          ''
            # 2. Hard limits for static pods
            control-plane-resource-limits:
              - kube-apiserver-memory=1792Mi
              - etcd-memory=1024Mi
              - kube-controller-manager-memory=512Mi

            # 3. Aggressive Component Tuning
            etcd-arg:
              # Lower the DB quota (default is 2G). 1G is plenty for 5 nodes.
              - "quota-backend-bytes=1073741824"  # TODO scale per node count
            kube-apiserver-extra-env:
              - "GOMEMLIMIT=1400MiB"
            kube-apiserver-arg:
              # Throttle read requests (LIST/WATCH from ArgoCD/Longhorn)
              - "max-requests-inflight=150"     # Default is 400
              # Throttle write requests (POST/PUT)
              - "max-mutating-requests-inflight=50" # Default is 200
              # Reduce default watch cache size for all resources (primarily CRDs)
              - "default-watch-cache-size=50"

            # 4. OS and Kubelet Protection
            # Keep eviction-hard (550Mi) and eviction-soft (750Mi) well above kernel
            # min/low watermarks so kubelet evicts pods before page-cache thrashing begins.
            kubelet-arg:
              - "kube-reserved=cpu=350m,memory=1200Mi"
              - "system-reserved=cpu=250m,memory=500Mi"
              - "eviction-hard=memory.available<550Mi,nodefs.available<10%"
              - "eviction-soft=memory.available<750Mi"
              - "eviction-soft-grace-period=memory.available=30s"
          ''
          + lib.optionalString isSingleNode "  - \"max-pods=200\"\n"
        else
          ''
            kubelet-arg:
              - "kube-reserved=cpu=250m,memory=500Mi"
              - "system-reserved=cpu=250m,memory=500Mi"
              - "eviction-hard=memory.available<550Mi,nodefs.available<10%"
              - "eviction-soft=memory.available<750Mi"
              - "eviction-soft-grace-period=memory.available=30s"
              - "pod-max-pids=1024"
          ''
      );

  systemd.services = lib.mkIf isRke2 (
    if isMaster then {
      rke2-server.restartTriggers = [
        config.environment.etc."rancher/rke2/config.yaml.d/99-protect-node.yaml".source
      ];
    } else {
      rke2-agent.restartTriggers = [
        config.environment.etc."rancher/rke2/config.yaml.d/99-protect-node.yaml".source
      ];
    }
  );
}
