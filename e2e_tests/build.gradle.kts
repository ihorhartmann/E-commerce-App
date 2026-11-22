import org.gradle.api.tasks.testing.logging.TestExceptionFormat
import org.gradle.api.tasks.testing.logging.TestLogEvent
import org.gradle.internal.os.OperatingSystem

plugins {
    kotlin("jvm") version "2.4.0"
}

group = "com.hartmann"
version = "1.0-SNAPSHOT"

repositories {
    mavenCentral()
}

dependencies {
    testImplementation("org.junit.jupiter:junit-jupiter:5.11.4")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher:1.11.4")
    testImplementation("io.rest-assured:rest-assured:5.5.1")
    testImplementation("org.awaitility:awaitility:4.3.0")
    testImplementation("org.assertj:assertj-core:3.27.7")
    testImplementation("com.fasterxml.jackson.module:jackson-module-kotlin:2.18.2")
    testImplementation("com.fasterxml.jackson.datatype:jackson-datatype-jsr310:2.18.2")
    testImplementation("org.postgresql:postgresql:42.7.13")
}

kotlin {
    jvmToolchain(26)
}

val repositoryDir: File = rootDir.parentFile
val clusterScripts: File = repositoryDir.resolve("infrastructure/kubernetes/scripts")

// The scripts are bash: Git's on Windows - not the bash.exe of System32, which is WSL's - any bash elsewhere
val bash: String =
    if (OperatingSystem.current().isWindows) {
        listOf("C:/Program Files/Git/bin/bash.exe", "C:/Program Files (x86)/Git/bin/bash.exe")
            .firstOrNull { File(it).isFile }
            ?: error("the e2e tasks need Git for Windows' bash")
    } else {
        "bash"
    }

/**
 * The values of example.env, overridden by .env's (untracked, with your Stripe keys) - the same files
 * start-k3d-stack.sh reads, so the tests and the cluster agree. A variable of the environment itself wins over both (CI
 * sets its own).
 */
fun readEnvFiles(): Map<String, String> =
    listOf("example.env", ".env")
        .map { repositoryDir.resolve(it) }
        .filter { it.isFile }
        .flatMap { file ->
            file.readLines()
                .map { it.trim() }
                .filter { it.isNotEmpty() && !it.startsWith("#") && it.contains('=') }
                .map { it.substringBefore('=') to it.substringAfter('=') }
        }
        .toMap()
        .filterKeys { System.getenv(it) == null }

/**
 * The secret `stripe listen` signs the webhooks it forwards with, for the secret key the tests use - asked for at every
 * run, as start-k3d-stack.sh asks for it for the cluster: Stripe changes it now and then, so .env's copy goes stale.
 * Null without the Stripe CLI or a test key, or when it gives none: .env's STRIPE_WEBHOOK_SECRET stays.
 */
fun stripeWebhookSecret(secretKey: String?): String? {
    if (secretKey == null || !secretKey.startsWith("sk_test_")) return null
    return try {
        val process = ProcessBuilder("stripe", "listen", "--print-secret", "--api-key", secretKey)
            .redirectError(ProcessBuilder.Redirect.DISCARD)
            .start()
        val secret = process.inputStream.bufferedReader().readText().trim()
        process.waitFor()
        secret.takeIf { it.startsWith("whsec_") }
    } catch (_: java.io.IOException) {
        null
    }
}

/**
 * Brings the local k3d cluster up to date: creates it if needed, builds and imports our images, applies the manifests
 * and waits until everything runs (infrastructure/kubernetes/scripts/start-k3d-stack.sh). -Pe2e.noBuild uses the images
 * already in the cluster; -Pe2e.skipUp leaves the cluster as it is.
 */
val e2eUp by tasks.registering(Exec::class) {
    group = "e2e"
    description = "Brings the local k3d cluster up to date for the e2e tests."
    onlyIf { !project.hasProperty("e2e.skipUp") }
    workingDir = repositoryDir
    val arguments = buildList {
        add(clusterScripts.resolve("start-k3d-stack.sh").path)
        if (project.hasProperty("e2e.noBuild")) add("--no-build")
    }
    commandLine(listOf(bash) + arguments)
}

val e2eDown by tasks.registering(Exec::class) {
    group = "e2e"
    description = "Deletes the local k3d cluster, its data too."
    workingDir = repositoryDir
    commandLine(bash, clusterScripts.resolve("delete-k3d-cluster.sh").path)
}

tasks.test {
    useJUnitPlatform()
    // e2e tests run against the whole stack in the cluster and hit real Stripe test-mode APIs -
    // they are slow and belong to their own CI stage, not the regular unit/integration test run.
    dependsOn(e2eUp)
    environment(readEnvFiles())
    // at run time, not on every Gradle invocation; CI sets STRIPE_WEBHOOK_SECRET itself
    doFirst {
        if (System.getenv("STRIPE_WEBHOOK_SECRET") == null) {
            val secretKey = System.getenv("STRIPE_SECRET_KEY") ?: readEnvFiles()["STRIPE_SECRET_KEY"]
            stripeWebhookSecret(secretKey)?.let { environment("STRIPE_WEBHOOK_SECRET", it) }
        }
    }
    systemProperty("junit.jupiter.execution.timeout.default", "5m")
    // a failed test's whole exception - its message and the cause - in the console, so CI's log says why it failed;
    // by default Gradle prints only the exception's class and line, the rest is in the HTML report, lost with the runner
    testLogging {
        events(TestLogEvent.FAILED)
        exceptionFormat = TestExceptionFormat.FULL
    }
}
