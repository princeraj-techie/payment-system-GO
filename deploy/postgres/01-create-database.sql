-- Runs once, when the postgres data volume is first created.
-- Once data per service: each service owns it data.

CREATE DATABASE wallet;
CREATE DATABASE auth;
CREATE DATABASE transfer;