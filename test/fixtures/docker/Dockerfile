FROM busybox:1.37-musl@sha256:ab3c17bffe320906cb217e1ef8d840a2c188a4a133b53216f6f10acb6360981d
RUN adduser -D -H -u 10001 app
COPY --chown=app index.html /www/index.html
USER 10001
EXPOSE 8080
HEALTHCHECK --interval=2s --timeout=2s --retries=10 CMD ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:8080/"]
CMD ["httpd", "-f", "-p", "8080", "-h", "/www"]
