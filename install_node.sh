#!/usr/bin/env bash
set -euo pipefail

# ESIMPSON VPN - Универсальный скрипт установки ноды
# Использование: ./install_node.sh <NODE_NAME> <PUBLIC_IP> [SNI]

NODE_NAME="${1:-}"
PUBLIC_IP="${2:-}"
SNI="${3:-www.microsoft.com}"

if [ -z "$NODE_NAME" ] || [ -z "$PUBLIC_IP" ]; then
    echo "Использование: $0 <NODE_NAME> <PUBLIC_IP> [SNI]"
    echo "Пример: $0 FI-1 89.167.33.200 www.microsoft.com"
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "Ошибка: скрипт должен запускаться от root"
    exit 1
fi

echo "=========================================="
echo "ESIMPSON VPN - Установка ноды $NODE_NAME"
echo "IP: $PUBLIC_IP"
echo "SNI: $SNI"
echo "=========================================="

# Определяем путь к Xray config (может быть /usr/local/etc/xray или /etc/xray)
XRAY_CONFIG_PATH="/usr/local/etc/xray/config.json"
if [ ! -f "$XRAY_CONFIG_PATH" ]; then
    XRAY_CONFIG_PATH="/etc/xray/config.json"
fi
XRAY_CONFIG_DIR=$(dirname "$XRAY_CONFIG_PATH")

# Шаг 1: Установка базовых утилит
echo "[1/8] Установка базовых утилит..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl jq ufw python3 python3-venv > /dev/null 2>&1

# Шаг 2: Настройка firewall
echo "[2/8] Настройка firewall..."
ufw allow 22/tcp > /dev/null 2>&1 || true
ufw allow 443/tcp > /dev/null 2>&1 || true
ufw allow 8443/tcp > /dev/null 2>&1 || true
ufw --force enable > /dev/null 2>&1 || true

# Шаг 3: Установка Xray
echo "[3/8] Установка Xray..."
if ! command -v xray >/dev/null 2>&1; then
    cd /root
    curl -L -o install-release.sh https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh
    bash install-release.sh install > /dev/null 2>&1
    rm -f install-release.sh
fi

# Проверяем, где установлен Xray
if [ -f "/usr/local/bin/xray" ]; then
    XRAY_BIN="/usr/local/bin/xray"
    XRAY_CONFIG_PATH="/usr/local/etc/xray/config.json"
    XRAY_CONFIG_DIR="/usr/local/etc/xray"
elif [ -f "/usr/bin/xray" ]; then
    XRAY_BIN="/usr/bin/xray"
    XRAY_CONFIG_PATH="/etc/xray/config.json"
    XRAY_CONFIG_DIR="/etc/xray"
else
    echo "Ошибка: Xray не установлен"
    exit 1
fi

# Шаг 4: Генерация REALITY ключей
echo "[4/8] Генерация REALITY ключей..."
REALITY_OUTPUT=$($XRAY_BIN x25519)
PRIVATE_KEY=$(echo "$REALITY_OUTPUT" | grep -i "PrivateKey" | awk '{print $2}' | tr -d ':')
PUBLIC_KEY=$(echo "$REALITY_OUTPUT" | grep -i "Password" | awk '{print $2}' | tr -d ':')

if [ -z "$PRIVATE_KEY" ] || [ -z "$PUBLIC_KEY" ]; then
    echo "Ошибка: не удалось сгенерировать REALITY ключи"
    echo "Вывод xray x25519:"
    echo "$REALITY_OUTPUT"
    exit 1
fi

SHORT_ID=$(openssl rand -hex 4)

echo "Private Key: $PRIVATE_KEY"
echo "Public Key: $PUBLIC_KEY"
echo "Short ID: $SHORT_ID"

# Шаг 5: Создание Xray config
echo "[5/8] Создание конфигурации Xray..."
mkdir -p "$XRAY_CONFIG_DIR"

cat > "$XRAY_CONFIG_PATH" <<EOF
{
  "inbounds": [
    {
      "tag": "vless-reality",
      "port": 443,
      "listen": "0.0.0.0",
      "protocol": "vless",
      "settings": {
        "clients": [],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${SNI}:443",
          "serverNames": ["${SNI}"],
          "privateKey": "${PRIVATE_KEY}",
          "shortIds": ["${SHORT_ID}"]
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    }
  ]
}
EOF

# Шаг 6: Запуск Xray
echo "[6/8] Запуск Xray..."
systemctl enable xray > /dev/null 2>&1 || true
systemctl restart xray
sleep 2

if ! systemctl is-active --quiet xray; then
    echo "Ошибка: Xray не запустился. Проверь конфигурацию."
    systemctl status xray --no-pager -l
    exit 1
fi

# Шаг 7: Создание node.json
echo "[7/8] Создание node.json..."
mkdir -p /etc/esimpson

# Генерируем API токен
API_TOKEN=$(openssl rand -hex 16)

cat > /etc/esimpson/node.json <<EOF
{
  "node_name": "${NODE_NAME}",
  "public_ip": "${PUBLIC_IP}",
  "api_token": "${API_TOKEN}",
  "tag": "vless-reality",
  "xray_config_path": "${XRAY_CONFIG_PATH}",
  "sni": "${SNI}",
  "public_key": "${PUBLIC_KEY}",
  "short_id": "${SHORT_ID}",
  "port": 443
}
EOF

chmod 600 /etc/esimpson/node.json

echo "API Token: $API_TOKEN"
echo "Сохрани этот токен - он понадобится для регистрации ноды в backend!"

# Шаг 8: Установка node-agent
echo "[8/8] Установка node-agent..."
APP_DIR="/opt/esimpson-node-agent"
mkdir -p "$APP_DIR"
cd "$APP_DIR"

# Создаем виртуальное окружение
if [ ! -d venv ]; then
    python3 -m venv venv
    ./venv/bin/pip install --upgrade pip -q
fi

# Устанавливаем зависимости
cat > requirements.txt <<'REQEOF'
fastapi==0.115.0
uvicorn[standard]==0.30.6
pydantic==2.9.2
REQEOF

./venv/bin/pip install -q -r requirements.txt

# Создаем структуру каталогов
mkdir -p esimpson_node_agent

# Создаем main.py для node-agent
cat > esimpson_node_agent/main.py <<'PYEOF'
import json
import subprocess
from pathlib import Path
from typing import Optional
from uuid import UUID

from fastapi import FastAPI, Header, HTTPException, Depends
from pydantic import BaseModel, ValidationError

NODE_CONFIG_PATH = Path("/etc/esimpson/node.json")

class NodeConfig(BaseModel):
    node_name: str
    public_ip: str
    api_token: str
    tag: str
    xray_config_path: str
    sni: str
    public_key: str
    short_id: str
    port: int = 443

def load_config() -> NodeConfig:
    if not NODE_CONFIG_PATH.exists():
        raise FileNotFoundError(f"{NODE_CONFIG_PATH} not found")
    try:
        data = json.loads(NODE_CONFIG_PATH.read_text())
        return NodeConfig(**data)
    except json.JSONDecodeError as e:
        raise RuntimeError(f"invalid JSON in {NODE_CONFIG_PATH}: {e}")
    except ValidationError as e:
        raise RuntimeError(f"invalid config fields in {NODE_CONFIG_PATH}: {e}")

def require_token(x_node_token: Optional[str] = Header(default=None)) -> NodeConfig:
    try:
        cfg = load_config()
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

    if not x_node_token or x_node_token != cfg.api_token:
        raise HTTPException(status_code=401, detail="invalid node token")
    return cfg

class UserCreateIn(BaseModel):
    uuid: UUID
    identifier: str

app = FastAPI(title="ESIMPSON node-agent")

def load_xray_config(path: str) -> dict:
    p = Path(path)
    if not p.exists():
        raise FileNotFoundError(f"{path} not found")
    try:
        return json.loads(p.read_text())
    except json.JSONDecodeError as e:
        raise RuntimeError(f"invalid JSON in {path}: {e}")

def save_xray_config(path: str, cfg: dict):
    p = Path(path)
    p.write_text(json.dumps(cfg, indent=2))

def reload_xray():
    proc = subprocess.run(["systemctl", "reload", "xray"], capture_output=True, text=True)
    if proc.returncode != 0:
        proc2 = subprocess.run(["systemctl", "restart", "xray"], capture_output=True, text=True)
        if proc2.returncode != 0:
            raise RuntimeError(f"failed to reload/restart xray: {proc.stderr} {proc2.stderr}")

@app.get("/health")
def health():
    try:
        cfg = load_config()
        return {"status": "ok", "node_name": cfg.node_name, "public_ip": cfg.public_ip}
    except Exception as e:
        return {"status": "error", "error": str(e)}

@app.get("/v1/info")
def v1_info(cfg: NodeConfig = Depends(require_token)):
    return {
        "node_name": cfg.node_name,
        "public_ip": cfg.public_ip,
        "tag": cfg.tag,
        "xray_config_path": cfg.xray_config_path,
        "sni": cfg.sni,
        "public_key": cfg.public_key,
        "short_id": cfg.short_id,
        "port": cfg.port
    }

@app.post("/v1/users")
def v1_users_create(body: UserCreateIn, cfg: NodeConfig = Depends(require_token)):
    try:
        xcfg = load_xray_config(cfg.xray_config_path)
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

    inbounds = xcfg.get("inbounds")
    if not isinstance(inbounds, list):
        raise HTTPException(status_code=500, detail="xray config missing inbounds")

    inbound = next((ib for ib in inbounds if ib.get("tag") == cfg.tag), None)
    if not inbound:
        raise HTTPException(status_code=500, detail=f"inbound with tag {cfg.tag} not found")

    settings = inbound.setdefault("settings", {})
    clients = settings.setdefault("clients", [])
    
    # Идемпотентно: не дублируем uuid
    for c in clients:
        if c.get("id") == str(body.uuid):
            break
    else:
        clients.append(
            {
                "id": str(body.uuid),
                "email": body.identifier,
                "flow": "xtls-rprx-vision"
            }
        )
        try:
            save_xray_config(cfg.xray_config_path, xcfg)
            reload_xray()
        except Exception as e:
            raise HTTPException(status_code=500, detail=f"failed to update xray: {e}")

    url = (
        f"vless://{body.uuid}@{cfg.public_ip}:{cfg.port}"
        f"?type=tcp&security=reality&pbk={cfg.public_key}"
        f"&flow=xtls-rprx-vision&sni={cfg.sni}&sid={cfg.short_id}"
        f"#{cfg.node_name}"
    )

    return {"link": url}

@app.delete("/v1/users/{uuid}")
def v1_users_delete(uuid: str, cfg: NodeConfig = Depends(require_token)):
    try:
        xcfg = load_xray_config(cfg.xray_config_path)
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

    inbounds = xcfg.get("inbounds")
    if not isinstance(inbounds, list):
        raise HTTPException(status_code=500, detail="xray config missing inbounds")

    inbound = next((ib for ib in inbounds if ib.get("tag") == cfg.tag), None)
    if not inbound:
        raise HTTPException(status_code=500, detail=f"inbound with tag {cfg.tag} not found")

    settings = inbound.setdefault("settings", {})
    clients = settings.setdefault("clients", [])
    new_clients = [c for c in clients if c.get("id") != uuid]
    if len(new_clients) == len(clients):
        return {"deleted": False, "reason": "not found"}

    settings["clients"] = new_clients
    try:
        save_xray_config(cfg.xray_config_path, xcfg)
        reload_xray()
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"failed to update xray: {e}")

    return {"deleted": True}
PYEOF

# Создаем systemd unit
cat > /etc/systemd/system/esimpson-node-agent.service <<EOF
[Unit]
Description=ESIMPSON Node Agent (FastAPI)
After=network.target

[Service]
User=root
Group=root
WorkingDirectory=$APP_DIR
ExecStart=$APP_DIR/venv/bin/uvicorn esimpson_node_agent.main:app --host 0.0.0.0 --port 8443
Restart=on-failure
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now esimpson-node-agent

sleep 2

if ! systemctl is-active --quiet esimpson-node-agent; then
    echo "Ошибка: node-agent не запустился"
    systemctl status esimpson-node-agent --no-pager -l
    exit 1
fi

echo ""
echo "=========================================="
echo "✅ Установка завершена успешно!"
echo "=========================================="
echo ""
echo "Информация о ноде:"
echo "  Имя: $NODE_NAME"
echo "  IP: $PUBLIC_IP"
echo "  API Token: $API_TOKEN"
echo "  Public Key: $PUBLIC_KEY"
echo "  Short ID: $SHORT_ID"
echo ""
echo "Проверка работы:"
echo "  curl http://$PUBLIC_IP:8443/health"
echo "  curl -H 'X-Node-Token: $API_TOKEN' http://$PUBLIC_IP:8443/v1/info"
echo ""
echo "Для регистрации в backend выполни:"
echo "  curl -X POST https://sub.esimpson.org/admin/nodes \\"
echo "    -H 'Content-Type: application/json' \\"
echo "    -d '{\"name\": \"$NODE_NAME\", \"public_ip\": \"$PUBLIC_IP\", \"api_base_url\": \"http://$PUBLIC_IP:8443\", \"api_token\": \"$API_TOKEN\"}'"
echo ""
