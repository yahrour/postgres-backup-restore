FROM postgres:18-alpine

RUN apk add --no-cache bash curl age aws-cli supercronic

WORKDIR /scripts

COPY ./scripts/ ./

RUN chmod +x ./*.sh

ENTRYPOINT ["/scripts/entrypoint.sh"]
