# Images for Twenty and its own database and queue. Dependabot keeps the tags
# and digests current; twenty.nix reads these FROM lines by stage name.
# Twenty upgrades across any number of releases from 1.23 on.
FROM docker.io/twentycrm/twenty:v2.75.0@sha256:9f3ee89cc9c002ac83a2d71e08dd7b2574b26ca5fed6fe197a02e665c4180653 AS twenty
FROM docker.io/library/postgres:16.16@sha256:8c56a5f8982cf54400049fdfa1887ac6c3894f9a3c2e1c96646a69a7b9751084 AS db
FROM docker.io/library/redis:8.12.1@sha256:0bcd6f821eb9c2f05eb90b2442f3dde12785a76d006f57b1c524a2ced486ff96 AS redis
