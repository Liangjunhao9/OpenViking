#!/bin/bash
# OpenViking Server 重启脚本
# 用法: bash restart.sh

set -e

# ========== 配置 ==========
SERVER_URL="http://127.0.0.1:1933"
LOG_DIR="/data/nvme0/liangjunhao/workspace/openviking/OpenViking-0.4.15/log"
LOG_FILE="$LOG_DIR/openviking.log"

# ========== 1. 创建日志目录 ==========
mkdir -p "$LOG_DIR"

# ========== 2. 停掉现有 Server ==========
echo ">>> 重启 OpenViking Server..."

EXISTING_PID=$(pgrep -f openviking-server || true)
if [ -n "$EXISTING_PID" ]; then
    echo "  停止现有 Server (PID: $EXISTING_PID)..."
    kill "$EXISTING_PID"
    sleep 3
    # 如果还没停，强制杀
    if pgrep -f openviking-server > /dev/null 2>&1; then
        echo "  强制终止 (PID: $EXISTING_PID)..."
        kill -9 "$EXISTING_PID" 2>/dev/null || true
        sleep 1
    fi
    echo "  已停止"
else
    echo "  无运行中的 Server"
fi

# ========== 3. 启动新 Server ==========
echo "  启动新 Server..."
echo "  日志: $LOG_FILE"

nohup openviking-server > "$LOG_FILE" 2>&1 &
SERVER_PID=$!
echo "  Server PID: $SERVER_PID"

# ========== 4. 等待 Server 就绪 ==========
echo "  等待 Server 就绪..."
MAX_WAIT=30
WAITED=0
while [ $WAITED -lt $MAX_WAIT ]; do
    if curl -s "$SERVER_URL/health" 2>/dev/null | grep -q '"healthy":true'; then
        echo "  Server 就绪 (${WAITED}s)"
        echo "  访问地址: $SERVER_URL"
        echo "  健康检查: $SERVER_URL/health"
        echo ">>> 重启完成"
        exit 0
    fi
    sleep 1
    WAITED=$((WAITED + 1))
done

echo "  [错误] Server ${MAX_WAIT}s 内未就绪"
echo "  查看日志: tail -50 $LOG_FILE"
exit 1
