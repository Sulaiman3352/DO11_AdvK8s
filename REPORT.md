## Part 1
-- first thing to create 3 VMs I used vagrant with next config file:
```
# -*- mode: ruby -*-
# vi: set ft=ruby :

Vagrant.configure("2") do |config|
  #config.vm.box = "ubuntu/jammy64"
  #config.vm.box = "cloud-image/ubuntu-24.04"
  config.vm.box = "bento/ubuntu-24.04"
  config.vm.synced_folder "./scripts", "/home/vagrant/scripts", create: true
  config.vm.synced_folder "../services", "/home/vagrant/services", create: true
  config.vm.synced_folder "./yaml", "/home/vagrant/yaml", create: true

  # Common Provider Configuration
  config.vm.provider "virtualbox" do |vb|
    vb.memory = "3584"
    vb.cpus = "2"
    vb.customize ["modifyvm", :id, "--nicpromisc2", "allow-all"] # reach the MetalLB IP from local
  end

  # Node Master
  config.vm.define "master01" do |manager|
    manager.vm.hostname = "master01"
    manager.vm.network "private_network", ip: "192.168.56.10"
    manager.vm.provision "shell", path: "./scripts/installK3s.sh"
    manager.vm.provision "shell", path: "./scripts/xtoken.sh"
  end

  # Worker 01
  config.vm.define "worker01" do |worker|
    worker.vm.hostname = "worker01"
    worker.vm.network "private_network", ip: "192.168.56.11"
    worker.vm.provision "shell", path: "./scripts/join.sh", env: {"NODE_IP" => "192.168.56.11"}
  end

  # Worker 02
  config.vm.define "worker02" do |worker|
    worker.vm.hostname = "worker02"
    worker.vm.network "private_network", ip: "192.168.56.12"
    worker.vm.provision "shell", path: "./scripts/join.sh", env: {"NODE_IP" => "192.168.56.12"}
  end
end
```
- Then to install k3s master, when vagrant boot the first VM will use the next script:
```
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
```
- Then for the works to join they have this script:
```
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
```
- Next we ssh to the master confirm the works joined
- ![](./img/001.png)

- Before deploying the Nginx Ingress Controller, we need to install MetalLB. The reason: when the ingress-nginx manifest creates a Service of type LoadBalancer, Kubernetes by default expects a cloud provider (AWS/GCP/Azure) to provision an external IP. On a bare-metal Vagrant cluster there is no cloud LB, so the Service would sit forever in <pending>. MetalLB fills this gap. It runs inside the cluster, watches for LoadBalancer services, and assigns each one an IP from a configured address pool. In L2 mode (the simplest deployment), it announces ownership of those IPs on the local network via gratuitous ARP, so other machines on the LAN route traffic to the cluster correctly. IP pool choice: the range 192.168.56.240–192.168.56.250 is reserved for MetalLB on the same subnet as the VMs (192.168.56.0/24). It avoids collision with the VMs themselves (.10, .11, .12) and any DHCP range. The Vagrantfile also sets nicpromisc2 allow-all on the VirtualBox host-only adapter, so the host machine can reach the MetalLB-assigned IP via ARP — without this, the host can ping the VMs but not the LoadBalancer IP. Two files are applied: `metallb-native.yaml` — the official installation manifest from the MetalLB project. `metallb-pool.yaml` — the IPAddressPool and L2Advertisement configuration:
```
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: lan-pool
  namespace: metallb-system
spec:
  addresses:
  - 192.168.56.240-192.168.56.250
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: lan-l2
  namespace: metallb-system
spec:
  ipAddressPools:
  - lan-pool
```
- ![](./img/002.png)
- ![](./img/003.png)

- Now we can deploy nginx without any problems:
- ![](./img/004.png)

- Next think to use domain name with certificate we need this next:
- ![](./img/005.png)
- and to genrate self sign certificate we need the next one:
- ![](./img/006.png)
- And lastly for certificate to sign any subdomain certificate we will use wildcard certificate:
- ![](./img/007.png)
- To confirm everything we run this command:
- ![](./img/008.png)

- Now the turn to start do pv and for that I will create a directory under data and confirm that:
- ![](./img/009.png)

- After that, we deploy postgress:
- ![](./img/010.png)
- ![](./img/011.png)
- ![](./img/012.png)
- Small note here; we can deploy `postgres-deploy.yaml` after we apply `secret.yaml` and `configmap.yaml`
- Then we can see postgress logs and it runs health:
- ![](./img/013.png)
- ![](./img/014.png)

- Let's confirm our secret is there:
- ![](./img/015.png)

- I would now to check my postgres if the tables are created and available for micro services:
- ![](./img/016.png)

- Next I wrote the file `ingress-gateway.yaml` and checked the old ingress nginx if they are running:
- ![](./img/017.png)
- ![](./img/018.png)

- Before we run the micro services we need rabbitmq first by use this command `kubectl apply -f 04-rabbitmq.yaml`
```
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rabbitmq
spec:
  replicas: 1
  selector:
    matchLabels: { app: rabbitmq }
  template:
    metadata:
      labels: { app: rabbitmq }
    spec:
      containers:
      - name: rabbitmq
        image: rabbitmq:3-management
        ports:
        - containerPort: 5672
        - containerPort: 15672
        env:
        - name: RABBITMQ_DEFAULT_USER
          valueFrom: { secretKeyRef: { name: app-secrets, key: RABBIT_MQ_USER } }
        - name: RABBITMQ_DEFAULT_PASS
          valueFrom: { secretKeyRef: { name: app-secrets, key: RABBIT_MQ_PASSWORD } }
---
apiVersion: v1
kind: Service
metadata:
  name: rabbitmq
spec:
  selector: { app: rabbitmq }
  ports:
  - name: amqp
    port: 5672
    targetPort: 5672
  - name: management
    port: 15672
    targetPort: 15672
```

- Now we are ready to deploy the micro services
- ![](./img/019.png)
- ![](./img/020.png)

- I tested the domain and it working after running this command "echo "192.168.56.10 gateway.tessiefr.lab" | sudo tee -a /etc/hosts"
- ![](./img/021.png)

- Small note that after spining all the pods I couldn't pass the postman test and I needed to modify ingress and I delete the old one called `ingress-gateway.yaml` and I wrote a new one called `ingress-app.yaml`:
```
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: app-ingress
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "true"
spec:
  ingressClassName: nginx
  tls:
  - hosts:
    - "*.tessiefr.lab"
    - "tessiefr.lab"
    secretName: wildcard-tessiefr-lab-tls
  rules:
  - host: gateway.tessiefr.lab
    http:
      paths:
      - pathType: Prefix
        path: "/api/v1/auth"
        backend:
          service:
            name: session-service
            port:
              number: 8081
      - pathType: Prefix
        path: "/"
        backend:
          service:
            name: gateway-service
            port:
              number: 8087
```
- And this solved me the gateway path is not correct for the postman test
- ![](./img/022.png)

- Next and final step now to install helm and Prometheus Operator
- ![](./img/023.png)

- After we download and install helm we need to add repo of Prometheus
- ![](./img/024.png)

- and then I faced premission promblem and to solve it and export the next line:
- ![](./img/025.png)
- and the result of command `kubectl get pods -n monitoring`:
- ![](./img/026.png)
