# Images for Twenty and its own database and queue. Dependabot keeps the tags
# and digests current; twenty.nix reads these FROM lines by stage name.
# Twenty upgrades across any number of releases from 1.23 on.
FROM docker.io/twentycrm/twenty:v2.68.1@sha256:d8ea29a7e755b0e12d8b03307a602aab340f4f951acefde22b16f897cd5158a4 AS twenty
FROM docker.io/library/postgres:16.16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a AS db
FROM docker.io/library/redis:8.12.1@sha256:0bcd6f821eb9c2f05eb90b2442f3dde12785a76d006f57b1c524a2ced486ff96 AS redis
