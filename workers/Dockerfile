FROM node:24-bookworm-slim AS build
WORKDIR /app
COPY package.json ./
RUN npm install --include=dev --no-audit --no-fund
COPY src ./src
COPY server ./server
RUN npm run build:server

FROM node:24-bookworm-slim
WORKDIR /app
COPY --from=build /app/dist/server.mjs ./dist/server.mjs
COPY migrations ./migrations
RUN mkdir /data && chown node:node /data
ENV HOST=0.0.0.0 PORT=8787 DATA_DIR=/data
USER node
EXPOSE 8787
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s CMD ["node", "-e", "fetch('http://127.0.0.1:'+process.env.PORT+'/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]
CMD ["node", "dist/server.mjs"]
