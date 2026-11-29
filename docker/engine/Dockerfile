FROM python:3.13-slim

WORKDIR /app

COPY pyproject.toml ./
COPY modelcall ./modelcall
RUN pip install --no-cache-dir ".[bedrock,vertex]" \
    && useradd --system --no-create-home modelcall

USER modelcall
ENV MODELCALL_HOST=0.0.0.0 \
    MODELCALL_PORT=8420
EXPOSE 8420

CMD ["modelcall", "serve", "--worker"]
