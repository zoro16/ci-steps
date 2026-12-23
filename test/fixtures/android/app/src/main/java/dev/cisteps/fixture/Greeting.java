package dev.cisteps.fixture;

public final class Greeting {
  private Greeting() {}

  public static String hello(String name) {
    return "hello " + name;
  }
}
