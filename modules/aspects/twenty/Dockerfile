# Images for Twenty and its own database and queue. Dependabot keeps the tags
# and digests current; twenty.nix reads these FROM lines by stage name.
# Upgrade Twenty one minor version at a time: each release migrates from the
# one before it.
FROM docker.io/twentycrm/twenty:v1.7.7@sha256:b7bf614d0fcdc69558729d34de848d3353d85d91681f9e2ed00a055951c96149 AS twenty
FROM docker.io/library/postgres:16.16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a AS db
FROM docker.io/library/redis:8.12.0@sha256:56a1737794e36c3ebe8a4544a8ab421af3ab1a6488fb2238aec228c404933fed AS redis
