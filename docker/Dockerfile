# 旁掛 OpenResty(sidecar/ 整個資料夾就是 prefix)
FROM openresty/openresty:1.27.1.2-alpine

WORKDIR /app
COPY sidecar/ ./

# conf 把 log 寫在 prefix/logs/,改連到 stdout/stderr,判定原因直接用 docker compose logs 看
RUN mkdir -p logs tmp \
 && ln -sf /dev/stdout logs/access.log \
 && ln -sf /dev/stderr logs/error.log

CMD ["openresty", "-p", "/app/", "-c", "conf/nginx.conf", "-g", "daemon off;"]
