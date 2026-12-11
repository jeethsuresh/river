val robolectricMirror = "https://maven-central.storage-download.googleapis.com/maven2/"

allprojects {
    repositories {
        google()
        maven {
            url = uri(robolectricMirror)
            content {
                includeModule("org.robolectric", "nativeruntime-dist-compat")
            }
        }
        mavenCentral()
    }
}

val newBuildDir: Directory = rootProject.layout.buildDirectory.dir("../../build").get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
    tasks.withType<Test>().configureEach {
        // Robolectric downloads instrumented SDKs outside Gradle's repositories.
        systemProperty("robolectric.dependency.repo.url", robolectricMirror)
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
