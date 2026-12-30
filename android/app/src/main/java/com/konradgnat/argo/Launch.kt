package com.konradgnat.argo

sealed interface Access {
    data object Locked : Access
    data class Empty(val owner: String) : Access
    data class Returning(val owner: String) : Access
}

enum class Screen { Landing, Login, Locked, Home }

fun launch(completed: Boolean, uid: String?, access: Access = Access.Locked): Screen {
    if (uid == null) return if (completed) Screen.Login else Screen.Landing
    return when (access) {
        Access.Empty(uid), Access.Returning(uid) -> Screen.Home
        else -> Screen.Locked
    }
}

fun words(value: String) = Regex("\\S+").findAll(value).count()
fun validAnswer(index: Int, value: String) = index != 1 || words(value) <= 750

val questions = listOf(
    "What should we call you?",
    "Tell us about yourself.",
    "What do you want to accomplish?",
    "What are your hobbies and passions?",
    "How old are you?",
    "What is your gender?",
    "What challenges would you solve in a snap?",
    "What are your favorite daily habits?",
    "What is your star sign?",
    "What is your marital status?",
    "Where do you live?",
    "What level of education have you completed?",
    "What do you do for work?",
    "What are your top three favorite movies?",
    "Who are your top three favorite artists?",
    "What are your top three favorite books?",
    "What languages do you speak?",
    "How would your friends describe you?",
)
