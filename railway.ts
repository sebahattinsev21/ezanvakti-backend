import { defineRailway, project, service } from "railway/iac";

const backend = service("muslumanim-backend", {
  // Connect the GitHub repository in Railway and set its service root to /backend.
  // The repository URL is intentionally not guessed or embedded here.
  builder: "RAILPACK",
  start: "npm start",
  healthcheck: "/health",
  healthcheckTimeout: 30,
  env: {
    NODE_ENV: "production",
    PRAYER_PROVIDER: "imsakiyem",
    IMSAKIYEM_BASE_URL: "https://ezanvakti.imsakiyem.com",
    IMSAKIYEM_COUNTRY_ID: "2",
    HOST: "0.0.0.0",
    // PORT is supplied by Railway and must not be hard-coded.
  },
});

export default defineRailway(() =>
  project("muslumanim", {
    resources: [backend],
  }),
);
