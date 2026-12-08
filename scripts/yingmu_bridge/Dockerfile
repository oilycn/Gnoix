# 影幕 JAR 桥接（Linux 容器）
#
# 先在宿主机运行 scripts/yingmu_bridge/setup.sh 生成 build/yingmu-bridge/runtime。
# 然后在仓库根目录：
#   docker build -f scripts/yingmu_bridge/Dockerfile -t yingmu-bridge .
#   docker run -d --name yingmu-bridge -p 9980:9980 \
#     -e YINGMU_BRIDGE_TOKEN=换成你的长随机串 \
#     -v yingmu-bridge-cache:/opt/yingmu-bridge/cache \
#     yingmu-bridge
#
FROM eclipse-temurin:21-jdk

RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home-dir /opt/yingmu-bridge yingmu

WORKDIR /opt/yingmu-bridge

# host.jar 和 lib 由 scripts/yingmu_bridge/setup.sh 生成，不随仓库提交。
COPY build/yingmu-bridge/ /opt/yingmu-bridge/runtime/
COPY scripts/yingmu_bridge/bridge.py /opt/yingmu-bridge/bridge.py

RUN mkdir -p /opt/yingmu-bridge/cache \
    && chown -R yingmu:yingmu /opt/yingmu-bridge

USER yingmu

ENV YINGMU_BRIDGE_BUILD=/opt/yingmu-bridge/runtime \
    YINGMU_BRIDGE_CACHE=/opt/yingmu-bridge/cache \
    YINGMU_BRIDGE_XMX=1g

EXPOSE 9980

CMD ["python3", "/opt/yingmu-bridge/bridge.py", "--host", "0.0.0.0", "--port", "9980"]
