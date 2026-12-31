SGP4 C implementation from [aholinch/sgp4](https://github.com/aholinch/sgp4/tree/552cb1489a52c3023ae70cb6c7e239e84c5950fe/src/c), released under the Unlicense (see LICENSE).
Original SHA-256 before trimming trailing whitespace

- SGP4.c 461c5c70e16c1de6b2e7850c0a45745288cdb3ab5c42b74bf24dbed3c2b4d027
- SGP4.h d12bf2f20a88aaa92fffc64f5292a93c84333d1b9ec2f8f8ada2ffae3dfd6762

FloeOrbit.c isolates the upstream names and passes validated GP elements directly to SGP4. No TLE truncation or string identifiers enter C. The UI uses approximate geometric directions only.
