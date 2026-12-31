allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}

// TEMP CI diagnostic: surface failure as annotation
gradle.buildFinished {
    val failure = result.failure
    if (failure != null) {
        val sw = java.io.StringWriter()
        failure.printStackTrace(java.io.PrintWriter(sw))
        val msg = sw.toString().take(8000)
            .replace("%", "%25").replace("\n", "%0A").replace("\r", "%0D")
        println("::error title=CI diagnostic::$msg")
    }
}
