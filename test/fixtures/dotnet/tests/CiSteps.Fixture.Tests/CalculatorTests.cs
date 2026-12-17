using CiSteps.Fixture;

namespace CiSteps.Fixture.Tests;

public class CalculatorTests
{
    [Fact]
    public void Adds() => Assert.Equal(5, Calculator.Add(2, 3));

    [Fact]
    [Trait("Category", "Integration")]
    public void AssemblyLoads() => Assert.Equal("CiSteps.Fixture", typeof(Calculator).Assembly.GetName().Name);
}
