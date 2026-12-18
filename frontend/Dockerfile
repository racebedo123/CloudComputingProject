# Web tier: Nginx serves the frontend and forwards /api to the API.
# The unprivileged image runs as a non-root user on port 8080.
FROM nginxinc/nginx-unprivileged:1.27-alpine

# Where Nginx sends /api requests.
ENV API_UPSTREAM=api:8000

# The image fills in ${API_UPSTREAM} and copies this into conf.d/ at startup.
COPY nginx/default.conf.template /etc/nginx/templates/default.conf.template
COPY index.html app.js style.css /usr/share/nginx/html/

EXPOSE 8080

HEALTHCHECK --interval=10s --timeout=3s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1:8080/nginx-health || exit 1
