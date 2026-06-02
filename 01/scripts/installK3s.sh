#!/bin/bash

apt update && apt install curl -y

swapoff -a
sed -i '/ swap / s/^/#/' /etc/fstab

curl -sfL https://get.k3s.io | sh -s - server \
  --disable=traefik \
  --disable=servicelb \
  --write-kubeconfig-mode=644 \
  --node-ip=192.168.56.10 \
  --advertise-address=192.168.56.10 \
  --flannel-iface=eth1
