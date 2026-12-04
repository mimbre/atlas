# rela for an Atlas environment on Fly. Built from the repository root:
#   fly deploy --config products/software_factory/environments/<env>/rela.toml   (CI does this on a merge)
# The base is Postgres's own Debian image, pinned by digest like rela by checksum: Postgres
# runs on this machine beside rela once an environment has moved to it (ADR-0008,
# platform/ops/rela-to-postgres.sh). A new Postgres major version is a release step:
# dump and restore (docs/guides/prod.md, "Postgres beside rela"); platform/atlas_facts/rela/
# scripts/postgres.sh's `pinned` names the same major and changes with it.
FROM postgres:18.7-bookworm@sha256:e742a2668255221388004f3a42b6150a2103f5054ab3a4a93ae9e4f01e551c35
# The base image sets LANG=en_US.utf8; the scripts sort and glob as on the core's image.
ENV LANG=C.UTF-8

RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates curl python3 python3-yaml sqlite3 \
  && rm -rf /var/lib/apt/lists/*

# The rela version start-test.sh pins, for this machine (linux_amd64), with its Postgres pair.
COPY platform/atlas_facts/rela/scripts /app/platform/atlas_facts/rela/scripts
RUN ATLAS_RELA_BIN=/app/bin /app/platform/atlas_facts/rela/scripts/start-test.sh install postgres

COPY products/software_factory/model/targets/rela/schema.yaml products/software_factory/model/targets/rela/data-entry.yaml products/software_factory/model/targets/rela/schedules.yaml products/software_factory/model/targets/rela/atlas.json products/software_factory/model/targets/rela/atlas.manifest.json /app/products/software_factory/model/targets/rela/
COPY products/software_factory/model/targets/rela/scripts /app/products/software_factory/model/targets/rela/scripts
COPY products/software_factory/model/targets/rela/modules /app/products/software_factory/model/targets/rela/modules
COPY products/software_factory/model/targets/rela/compositions /app/products/software_factory/model/targets/rela/compositions
RUN python3 /app/platform/atlas_facts/rela/scripts/verify.py /app/products/software_factory/model/targets/rela
COPY platform/ops/apply-move.sh platform/ops/rela-run.sh platform/ops/rela-gate.py platform/ops/counts.sh platform/ops/manifest.sh platform/ops/rela-to-postgres.sh /app/platform/ops/

# Not the base image's entrypoint (it would initialise a cluster in its own place).
ENTRYPOINT []
CMD ["/app/platform/ops/rela-run.sh"]
