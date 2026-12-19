FROM node:24-alpine
WORKDIR /app
COPY server.mjs ./server.mjs
ENV HOST=0.0.0.0
ENV PORT=8787
ENV DATA_DIR=/data
VOLUME ["/data"]
EXPOSE 8787
CMD ["node", "server.mjs"]
