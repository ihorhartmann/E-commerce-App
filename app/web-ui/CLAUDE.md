# Web UI Architecture

**Architecture:** MVVM, packages by feature

**Language:** Kotlin/JS (compiled to JavaScript, bundled by webpack)

**Technologies:** Compose HTML, Ktor Client, kotlinx.serialization, kotlinx.coroutines, Stripe.js; nginx in the container

## What it is

A browser client of the services, for every role: the catalog (everyone; admins create and edit products), the cart
and checkout with the Stripe payment (customers), the customer's orders, and the courier's shipments. It holds no
business rules of its own beyond checking a form before sending it - the services own all of them.

## Deployment and authentication

* The production build is static files (`build/dist/js/productionExecutable`), served by nginx
  (`nginx/default.conf.template`) - and nothing else; an `/api` path that reaches it is one no route takes, answered
  with a 404 problem. Traefik stands in front of it and sends `/oauth2/*` to oauth2-proxy and the API's paths to the
  services on the same origin (`infrastructure/kubernetes/base/ecommerce/routes.yaml`), so the browser sees a single
  origin: oauth2-proxy's session cookie and the OAuth2 redirects work without CORS. Neither knows anything about the UI.
* Signing in is a full page navigation to `/oauth2/start?rd=<the current page>`; signing out one to
  `/oauth2/sign_out?rd=/`, which ends the Keycloak session too (`BrowserAuthFlowLauncher`). The browser never sees a
  token - only the `HttpOnly` session cookie.
* `GET /oauth2/userinfo` (oauth2-proxy's own endpoint) tells who is signed in - `user` is the token's `sub` - and their
  roles (`groups`, from the realm client's `roles` claim); `401` means a guest, which the browser's console shows as a
  failed request on a guest's page load. The UI uses the roles only to choose what to show - every service still
  checks them itself.
* Every state-changing request carries an `Idempotency-Key` (`HttpClientFactory`); a request that got no response at
  all is retried with the same key. No CSRF token: the session cookie is `SameSite=Lax`, and Traefik routes no cookie
  request to the API that the browser marks as coming from another site.
* Values that differ per environment come from `/config.json`, which nginx renders from env vars (in development,
  the dev server - `webpack.config.d/dev-server.js`). The container doesn't start if `WEB_UI_PORT` or
  `STRIPE_PUBLISHABLE_KEY` is missing (`nginx/00-require-env.sh`).
* The Stripe card form is Stripe's own iframe, mounted into a plain `<div>` the checkout screen renders; Stripe.js is
  loaded from Stripe's domain by `index.html`, never bundled.

## Packages

```text
com.hartmann/
├── Main.kt                                  start-up: loads /config.json, then renders the app
├── app/                                     App (the shell: top bar, screen per role) with its SessionViewModel,
│                                            AppDependencies (wiring)
├── core/                                    shared by every feature, depends on none of them
│   ├── network/                             the Ktor client, error statuses (exception/), shared DTOs (dto/),
│   │                                        /config.json
│   ├── model/                               Money (minor units - JS has no decimal type), Page
│   ├── ui/                                  reusable composables (buttons, fields, dialog, pagination, toasts)
│   ├── error/                               ErrorHandler, launchSafely (a ViewModel's coroutines)
│   ├── notification/                        Notifier (toasts)
│   └── auth/                                the session: who is signed in (SessionApi, CurrentUser, Role),
│                                            AuthFlowLauncher (starts sign in/out)
└── feature/
    ├── catalog/     products (inventory)     CatalogViewModel, CatalogScreen
    ├── cart/        the cart (sessionStorage) CartStore
    ├── checkout/    cart, address, payment    CheckoutViewModel, CheckoutScreen, payment/ (PaymentGateway, Stripe)
    ├── order/       the customer's orders     OrdersViewModel, OrdersScreen; OrderApi, also used by checkout
    └── shipment/    the courier's shipments   ShipmentsViewModel, ShipmentsScreen
```

Features may use each other (checkout orders through `order/` and empties `cart/`; catalog fills `cart/`); `core/`
never uses a feature.

Within a feature package:

* `XxxScreen.kt` - composables only: renders the ViewModel's state and passes user actions to it.
* `XxxViewModel.kt` - the screen's state (`StateFlow`) and actions. It depends on interfaces only (`XxxApi`,
  `CartStore`, `PaymentGateway`, `Notifier`, `ErrorHandler`), and runs its work on the screen's own coroutine scope,
  so leaving the screen cancels whatever still runs (e.g. polling an order). It's a plain class: its actions run
  through `scope.launchSafely(errorHandler) { ... }`, which hands any failure to the `ErrorHandler`.
* `XxxApi.kt` - the port: suspend functions taking and returning `model/` types. `KtorXxxApi.kt` implements it; its
  wire format lives in `dto/`, with `fromXxx`/`toXxx` mappers next to each DTO.
* `model/` - the UI's own types, with the logic that belongs to them (e.g. `OrderStatus.isCancellable`,
  `ProductForm.validationError`).

There are no use cases or repositories between a ViewModel and its API: the UI has no business logic for them to
hold.

## Running

* Production bundle: `./gradlew jsBrowserDistribution`.
* Dev server, for working on the UI: it serves the app straight from the sources and reloads the page on every
  change, instead of the `web-ui` image, which has to be rebuilt for each one. The rest of the stack runs in the local
  cluster (`infrastructure/kubernetes/scripts/start-k3d-stack.sh`); the dev server serves the app on its own port and
  forwards the API's and oauth2-proxy's paths to the cluster's shop origin (`webpack.config.d/dev-server.js`):
  `WEB_UI_PORT=3000 SHOP_URL=http://localhost STRIPE_PUBLISHABLE_KEY=pk_test_... ./gradlew jsBrowserDevelopmentRun --continuous`.
  After signing in, oauth2-proxy brings the browser back to the cluster's own UI (http://localhost): the session cookie
  is the host's, whatever the port, so http://localhost:3000 is signed in too.
* Tests: `./gradlew jsNodeTest`.

## Tests

The ViewModels are unit-tested (`src/jsTest`), and so is `ensureSuccess` - the one place that reads the services'
error responses (RFC 9457 problem details), with Ktor's `MockEngine` answering real response bodies. The tests follow
the root CLAUDE.md test rules, with these differences forced by the platform:

* Mocks are made with [Mokkery](https://mokkery.dev) (`mock<T>()`, `everySuspend`, `verifySuspend(exactly(n))`,
  `verify(not)`): MockK and Mockito rely on the JVM and don't run on Kotlin/JS. Mokkery generates mocks at compile
  time, so it mocks interfaces - another reason ViewModels depend on interfaces only.
* `@TestInstance(TestInstance.Lifecycle.PER_METHOD)` doesn't apply: it's a JUnit 5 annotation, and Kotlin/JS tests
  run on `kotlin.test` (Mocha on Node), which always creates a new instance of the test class per test.
* The tests run on Node.js, which has no DOM: nothing a ViewModel touches may need the browser (e.g. the payment form
  is mounted by a CSS selector, not by an `HTMLElement`).
* A ViewModel under test gets `backgroundScope` of `runTest`; `runCurrent()`/`advanceTimeBy()` drive its coroutines,
  so a polling loop doesn't keep the test from finishing.
