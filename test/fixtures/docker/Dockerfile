FROM busybox:1.38-musl@sha256:d08c8fa1bd2ff48a2e28bab531d5076edf66eed42730a526557206210ebe529c
RUN adduser -D -H -u 10001 app
COPY --chown=app index.html /www/index.html
USER 10001
EXPOSE 8080
HEALTHCHECK --interval=2s --timeout=2s --retries=10 CMD ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:8080/"]
CMD ["httpd", "-f", "-p", "8080", "-h", "/www"]
