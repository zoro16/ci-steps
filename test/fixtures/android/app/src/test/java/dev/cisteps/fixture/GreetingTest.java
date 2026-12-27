package dev.cisteps.fixture;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

public class GreetingTest {
  @Test
  public void greets() {
    assertEquals("hello ci", Greeting.hello("ci"));
  }

  // CI_STEPS_FAIL_TEST=true: the must-fail self-test.
  @Test
  public void failsOnRequest() {
    assertEquals("false", String.valueOf(Boolean.parseBoolean(System.getenv("CI_STEPS_FAIL_TEST"))));
  }
}
