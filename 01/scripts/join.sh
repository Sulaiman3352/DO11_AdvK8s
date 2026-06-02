#! /bin/bash

export NODE_TOKEN=$(sudo cat /home/vagrant/scripts/token.txt)

swapoff -a
sed -i '/ swap / s/^/#/' /etc/fstab

# Wait for master API to be reachable
until curl -sk https://192.168.56.10:6443 >/dev/null 2>&1; do
  echo "Waiting for master API..."
  sleep 5
done

curl -sfL https://get.k3s.io | K3S_URL=https://192.168.56.10:6443 K3S_TOKEN=${NODE_TOKEN} \
  INSTALL_K3S_EXEC="--node-ip=${NODE_IP} --flannel-iface=eth1" sh -
