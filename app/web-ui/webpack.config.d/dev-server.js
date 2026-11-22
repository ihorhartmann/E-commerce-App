// Dev server only (./gradlew jsBrowserDevelopmentRun): it plays the part Traefik and nginx play in the cluster -
// forwards the API's and oauth2-proxy's paths to the local cluster's shop origin, serves the app and /config.json from
// env vars. The production bundle has no devServer section.
if (config.devServer) {
    const required = ["WEB_UI_PORT", "SHOP_URL", "STRIPE_PUBLISHABLE_KEY"];
    const missing = required.filter((name) => !process.env[name]);
    if (missing.length > 0) {
        throw new Error(`The dev server needs these environment variables: ${missing.join(", ")}`);
    }

    config.devServer.port = Number(process.env.WEB_UI_PORT);
    config.devServer.proxy = [
        {
            context: ["/api", "/oauth2"],
            target: process.env.SHOP_URL,
            // keep the browser's Host header (localhost): Traefik routes the shop by it, ignoring the port
            changeOrigin: false,
            xfwd: true,
        },
    ];
    config.devServer.setupMiddlewares = (middlewares, devServer) => {
        devServer.app.get("/config.json", (request, response) => {
            response.json({stripePublishableKey: process.env.STRIPE_PUBLISHABLE_KEY});
        });
        return middlewares;
    };
}
