# The coordinator. It has no shell and no agents in it, and needs none: agents run on a worker.
FROM golang:1.27.3-trixie@sha256:af1bfc2614ebb1dbd31af514b78740fd678850e76498762b425ecee4c5c6ea80 AS build
WORKDIR /src
COPY services/ .
RUN CGO_ENABLED=0 go build -trimpath -ldflags=-s -o /doomspeed ./cmd/doomspeed && mkdir /data

FROM scratch
COPY --from=build /doomspeed /doomspeed
# Who to believe when a connector says who it is.
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
# A new volume takes its owner from here.
COPY --from=build --chown=65532:65532 /data /data
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/doomspeed"]
CMD ["serve"]
